//
// Created by benny on 8/28/26.
//

#include "transport/quic_client.hpp"
#include "transport/quic_server.hpp"
#include "transport/quic_transport.hpp"
#include "transport/quic_egress.hpp"
#include "util/exact_io.hpp"
#include "core/protocol.hpp"
#include "util/constants.hpp"
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <fstream>
#include <memory>
#include <future>
#include <stdexcept>
#include <string>
#include <thread>
#include <array>
#include <cstring>
#include <gtest/gtest.h>

// ── Helpers ───────────────────────────────────────────────────────────────────

struct QuicListener {
    int      fd;
    uint16_t port;
};

// quic_listen binds INADDR_ANY:0, kernel assigns — same trick as make_listen_socket
static QuicListener make_quic_listener() {
    int fd = quic_listen(0);

    sockaddr_in addr{};
    socklen_t len = sizeof(addr);
    if (::getsockname(fd, reinterpret_cast<sockaddr*>(&addr), &len) < 0) {
        ::close(fd);
        throw std::runtime_error("getsockname() failed");
    }
    return {fd, ntohs(addr.sin_port)};
}

struct TempCert {
    std::string cert_path;
    std::string key_path;

    TempCert(std::string cert_path, std::string key_path)
        : cert_path(std::move(cert_path)), key_path(std::move(key_path)) {}

    ~TempCert() {
        if (!cert_path.empty()) { ::unlink(cert_path.c_str()); }
        if (!key_path.empty())  { ::unlink(key_path.c_str()); }
    }
    // move-only
    TempCert(const TempCert&) = delete;
    TempCert& operator=(const TempCert&) = delete;
    TempCert(TempCert&& other) noexcept
        : cert_path(std::move(other.cert_path)),
          key_path(std::move(other.key_path)) {}
};

// self-signed, both endpoints ours — client runs SSL_VERIFY_NONE
static TempCert make_temp_cert() {
    char cert_tmpl[] = "/tmp/embr_quic_cert_XXXXXX";
    char key_tmpl[]  = "/tmp/embr_quic_key_XXXXXX";

    int cert_fd = ::mkstemp(cert_tmpl);
    int key_fd  = ::mkstemp(key_tmpl);
    if (cert_fd < 0 || key_fd < 0) { throw std::runtime_error("mkstemp() failed"); }
    ::close(cert_fd);
    ::close(key_fd);

    const std::string cmd =
        "openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost"
        " -keyout " + std::string{key_tmpl} +
        " -out "    + std::string{cert_tmpl} + " 2>/dev/null";

    if (std::system(cmd.c_str()) != 0) {
        ::unlink(cert_tmpl);
        ::unlink(key_tmpl);
        throw std::runtime_error("openssl req failed");
    }
    return {std::string{cert_tmpl}, std::string{key_tmpl}};
}

struct TempFile {
    int         fd;
    std::string path;

    TempFile(int fd, std::string path) : fd(fd), path(std::move(path)) {}

    ~TempFile() {
        if (fd >= 0) { ::close(fd); }
        if (!path.empty()) { ::unlink(path.c_str()); }
    }
    // move-only
    TempFile(const TempFile&) = delete;
    TempFile& operator=(const TempFile&) = delete;
    TempFile(TempFile&& other) noexcept
        : fd(other.fd), path(std::move(other.path)) { other.fd = -1; }
};

static TempFile make_tempfile() {
    char tmpl[] = "/tmp/embr_test_XXXXXX";
    int fd = ::mkstemp(tmpl);
    if (fd < 0) { throw std::runtime_error("mkstemp() failed"); }
    return {fd, std::string{tmpl}};
}

static void fill_pattern(uint8_t* buf, size_t len) {
    for (size_t i = 0; i < len; i++) {
        buf[i] = static_cast<uint8_t>(i & 0xFF);
    }
}

// one environment variable set for a scope, then put back as it was
struct ScopedEnv {
    std::string name;
    std::string saved;
    bool had;
    ScopedEnv(const char* variable, const char* value) : name(variable) {
        const char* prev = std::getenv(variable);
        had = prev != nullptr;
        if (had) { saved = prev; }
        ::setenv(variable, value, 1);
    }
    ~ScopedEnv() {
        if (had) { ::setenv(name.c_str(), saved.c_str(), 1); } else { ::unsetenv(name.c_str()); }
    }
    ScopedEnv(const ScopedEnv&) = delete;
    ScopedEnv& operator=(const ScopedEnv&) = delete;
};

// ── Handshake_Completes ───────────────────────────────────────────────────────

TEST(QuicTransport, Handshake_Completes) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    // quic_accept throwing inside a jthread would terminate, capture instead
    std::string                server_err;
    std::unique_ptr<Transport> server_side;

    std::jthread server([listen_fd, &cert, &server_err, &server_side]() {
        try {
            server_side = quic_accept(listen_fd, cert.cert_path, cert.key_path);
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    // socket is bound before the thread starts, so the Initial is buffered
    auto client = quic_connect("127.0.0.1", port);
    server.join();

    EXPECT_TRUE(server_err.empty()) << server_err;
    EXPECT_NE(client, nullptr);
    EXPECT_NE(server_side, nullptr);
}

// ── Accept_IgnoresPacketsThatCannotStartAConnection ───────────────────────────

TEST(QuicTransport, Accept_IgnoresPacketsThatCannotStartAConnection) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();
    const timeval give_up{5, 0}; // if no client gets in, fail the test instead of listening forever
    ::setsockopt(listen_fd, SOL_SOCKET, SO_RCVTIMEO, &give_up, sizeof(give_up));

    constexpr size_t kLen = 8;
    std::array<uint8_t, kLen> sent{};
    std::array<uint8_t, kLen> got{};
    fill_pattern(sent.data(), kLen);

    std::string server_err;
    std::jthread server([listen_fd, &cert, &server_err, &got]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            recv_exact(*t, got.data(), kLen);
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    int fd = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    ASSERT_GE(fd, 0);
    sockaddr_in dst{};
    dst.sin_family      = AF_INET;
    dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    dst.sin_port        = htons(port);

    // 1. zeroed datagram: short-header form, never a valid Initial
    const uint8_t junk[64] = {};
    ::sendto(fd, junk, sizeof(junk), 0, reinterpret_cast<sockaddr*>(&dst), sizeof(dst));

    // 2. a well-formed Initial header over a payload that cannot decrypt: ngtcp2 starts a
    //    connection, discards the packet and asks for the state to be dropped - the same
    //    answer it gives when a client's real first packet was lost and its second arrives first
    std::array<uint8_t, 1200> undecryptable{};
    undecryptable.fill(0xAA);
    size_t at = 0;
    undecryptable[at++] = 0xc3;                                   // long header, Initial
    undecryptable[at++] = 0; undecryptable[at++] = 0;
    undecryptable[at++] = 0; undecryptable[at++] = 1;             // version 1
    undecryptable[at++] = 16; at += 16;                           // dcid
    undecryptable[at++] = 16; at += 16;                           // scid
    undecryptable[at++] = 0;                                      // token length
    const size_t rest = undecryptable.size() - at - 2;
    undecryptable[at++] = static_cast<uint8_t>(0x40 | (rest >> 8)); // 2-byte varint length
    undecryptable[at++] = static_cast<uint8_t>(rest & 0xff);
    ::sendto(fd, undecryptable.data(), undecryptable.size(), 0,
             reinterpret_cast<sockaddr*>(&dst), sizeof(dst));
    ::close(fd);

    // 3. a real client still gets in
    {
        auto client = quic_connect("127.0.0.1", port);
        send_exact(*client, sent.data(), kLen);
    }
    server.join();

    EXPECT_TRUE(server_err.empty()) << server_err;
    EXPECT_EQ(got, sent);
}

// ── SendRecv_Echo ─────────────────────────────────────────────────────────────

TEST(QuicTransport, SendRecv_Echo) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    constexpr size_t kLen = 1024;
    std::array<uint8_t, kLen> send_buf{};
    std::array<uint8_t, kLen> recv_buf{};
    fill_pattern(send_buf.data(), kLen);

    std::string server_err;

    // server: accept → recv_exact → send_exact (echo)
    std::jthread server([listen_fd, &cert, &server_err]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            std::array<uint8_t, kLen> tmp{};
            recv_exact(*t, tmp.data(), kLen);
            send_exact(*t, tmp.data(), kLen);
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    auto client = quic_connect("127.0.0.1", port);
    send_exact(*client, send_buf.data(), kLen);
    recv_exact(*client, recv_buf.data(), kLen);

    server.join();

    EXPECT_TRUE(server_err.empty()) << server_err;
    EXPECT_EQ(std::memcmp(send_buf.data(), recv_buf.data(), kLen), 0);
}

// ── ProtocolRoundTrip ─────────────────────────────────────────────────────────

TEST(QuicTransport, ProtocolRoundTrip) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    std::string server_err;
    std::string server_token;

    // server: accept → recv HANDSHAKE → reply COMPLETE
    std::jthread server([listen_fd, &cert, &server_err, &server_token]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            Message received = recv_msg(*t);
            if (received.type != MsgType::HANDSHAKE) {
                server_err = "server: expected HANDSHAKE";
                return;
            }
            server_token = parse_handshake(received).token;
            send_msg(*t, make_complete());
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    auto client = quic_connect("127.0.0.1", port);
    send_msg(*client, make_handshake(HandshakePayload{"Kf3xQ9mZ"}));
    Message reply = recv_msg(*client);

    server.join();

    EXPECT_TRUE(server_err.empty()) << server_err;
    EXPECT_EQ(server_token, "Kf3xQ9mZ");
    EXPECT_EQ(reply.type, MsgType::COMPLETE);
}

// ── ProtocolSequence ──────────────────────────────────────────────────────────
// four messages back to back — catches framing that only works one at a time

TEST(QuicTransport, ProtocolSequence) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    constexpr uint32_t kChunkCount = 3;
    std::array<uint8_t, HASH_SIZE> hash0{}, hash1{}, hash2{};
    hash0.fill(0xAA); hash1.fill(0xBB); hash2.fill(0xCC);

    std::string server_err;
    FileMeta    server_meta{};
    uint32_t    server_req_index = 0;

    // server: FILE_META → CHUNK_REQ, then CHUNK_HDR → COMPLETE
    std::jthread server([listen_fd, &cert, &server_err,
                         &server_meta, &server_req_index]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            server_meta = parse_filemeta(recv_msg(*t));
            send_msg(*t, make_chunk_req(ChunkReq{1}));
            server_req_index = parse_chunk_hdr(recv_msg(*t)).chunk_index;
            send_msg(*t, make_complete());
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    FileMeta meta{
        .file_name    = "testfile.iso",
        .file_size    = 3ULL * CHUNK_SIZE,
        .chunk_size   = static_cast<uint32_t>(CHUNK_SIZE),
        .chunk_count  = kChunkCount,
        .chunk_hashes = {hash0, hash1, hash2},
    };

    auto client = quic_connect("127.0.0.1", port);
    send_msg(*client, make_filemeta(FileMeta{meta}));

    ChunkReq req = parse_chunk_req(recv_msg(*client));
    send_msg(*client, make_chunk_hdr(ChunkHdr{.chunk_index = req.chunk_index}));
    Message done = recv_msg(*client);

    server.join();

    EXPECT_TRUE(server_err.empty()) << server_err;
    EXPECT_EQ(server_meta.file_name,   meta.file_name);
    EXPECT_EQ(server_meta.file_size,   meta.file_size);
    EXPECT_EQ(server_meta.chunk_count, kChunkCount);
    ASSERT_EQ(server_meta.chunk_hashes.size(), kChunkCount);
    EXPECT_EQ(server_meta.chunk_hashes[0], hash0);
    EXPECT_EQ(server_meta.chunk_hashes[2], hash2);
    EXPECT_EQ(req.chunk_index,     1U);
    EXPECT_EQ(server_req_index,    1U);
    EXPECT_EQ(done.type,           MsgType::COMPLETE);
}

// ── Close_AfterData_PeerDrainsThenRecvReturnsZero ─────────────────────────────

TEST(QuicTransport, Close_AfterData_PeerDrainsThenRecvReturnsZero) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    constexpr size_t kLen = 64;
    std::array<uint8_t, kLen> send_buf{};
    fill_pattern(send_buf.data(), kLen);

    std::string server_err;
    ssize_t     eof_result = -99;

    // server: drain the payload, then the next recv() must see the peer's orderly close
    std::jthread server([listen_fd, &cert, &server_err, &eof_result]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            std::array<uint8_t, kLen> tmp{};
            recv_exact(*t, tmp.data(), kLen);
            eof_result = t->recv(tmp.data(), tmp.size());
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    auto client = quic_connect("127.0.0.1", port);
    send_exact(*client, send_buf.data(), kLen);
    client.reset(); // NO_ERROR close, sent once the payload is acked

    server.join();

    EXPECT_TRUE(server_err.empty()) << server_err;
    EXPECT_EQ(eof_result, 0); // clean EOF, not -1
}

// ── Close_PeerRecvReturnsZero ─────────────────────────────────────────────────

TEST(QuicTransport, Close_PeerRecvReturnsZero) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    std::string server_err;
    ssize_t     eof_result = -99;

    std::promise<void> accepted;
    auto accepted_ready = accepted.get_future();

    // server: no data ever arrives, only the client's CONNECTION_CLOSE
    std::jthread server([listen_fd, &cert, &server_err, &eof_result, &accepted]() {
        std::unique_ptr<Transport> t;
        try {
            t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
        } catch (const std::exception& e) {
            server_err = e.what();
        }
        accepted.set_value(); // exactly once, succ or fail
        if (!t) { return; }
        try {
            uint8_t buf[64];
            eof_result = t->recv(buf, sizeof(buf));
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });


    {
        auto client = quic_connect("127.0.0.1", port);
        // client completes ASAP it processes the server's Fin, could precede over client's Fin
        accepted_ready.wait();
    } // destructs: NO_ERROR close

    server.join();

    EXPECT_TRUE(server_err.empty()) << server_err;
    EXPECT_EQ(eof_result, 0); // orderly close reads as EOF, same as TCP
}

// ── Connect_CertHash ──────────────────────────────────────────────────────────

TEST(QuicTransport, Connect_AcceptsMatchingCertHash) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    std::string server_err;
    std::jthread server([listen_fd, &cert, &server_err]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            uint8_t buf[8];
            (void)t->recv(buf, sizeof(buf)); // until the client's orderly close
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    const std::string cert_hash = quic_cert_hash(cert.cert_path).substr(0, 32);
    {
        auto client = quic_connect("127.0.0.1", port, cert_hash);
        EXPECT_NE(client, nullptr);
    }
    server.join();
    EXPECT_TRUE(server_err.empty()) << server_err;
}

TEST(QuicTransport, Connect_RejectsOtherCertHash) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    std::jthread server([listen_fd, &cert]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            uint8_t buf[8];
            (void)t->recv(buf, sizeof(buf));
        } catch (const std::exception&) {} // the client walks away: either outcome is fine here
    });

    std::string wrong = quic_cert_hash(cert.cert_path).substr(0, 32);
    wrong[0] = (wrong[0] == '0') ? '1' : '0';
    EXPECT_THROW(quic_connect("127.0.0.1", port, wrong), std::runtime_error);
    server.join();
}

// ── SendFile_RecvFile_Aligned ─────────────────────────────────────────────────

TEST(QuicTransport, SendFile_RecvFile_Aligned) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    constexpr size_t kLen = 64 * 1024;

    auto src = make_tempfile();
    std::vector<uint8_t> pattern(kLen);
    fill_pattern(pattern.data(), kLen);
    ::write(src.fd, pattern.data(), kLen);

    auto dst = make_tempfile();
    ::ftruncate(dst.fd, static_cast<off_t>(kLen));

    std::string server_err;

    // server: accept -> recv_file -> 1-byte ack, so the client can retire its blocks
    std::jthread server([listen_fd, &cert, dst_fd = dst.fd, &server_err]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            t->recv_file(dst_fd, 0, kLen);
            const uint8_t ack = 1;
            send_exact(*t, &ack, 1);
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    auto client = quic_connect("127.0.0.1", port);
    client->send_file(src.fd, 0, kLen / 2);
    client->send_file(src.fd, kLen / 2, kLen / 2); // split send to make deque hold multi-entries

    uint8_t ack = 0;
    recv_exact(*client, &ack, 1); // returns only once the server has every byte

    server.join();
    ::close(listen_fd);

    EXPECT_TRUE(server_err.empty()) << server_err;
    EXPECT_EQ(ack, 1);

    // block 1 retires long before block 2 is sent: proves the ack callback fires
    auto* qt = dynamic_cast<QuicTransport*>(client.get());
    ASSERT_NE(qt, nullptr);
    EXPECT_LT(qt->unacked_bytes(), kLen); // unacked_bytes() can be 0, 32768 or 65536

    std::vector<uint8_t> src_buf(kLen), dst_buf(kLen);
    ::pread(src.fd, src_buf.data(), kLen, 0);
    ::pread(dst.fd, dst_buf.data(), kLen, 0);
    EXPECT_EQ(std::memcmp(src_buf.data(), dst_buf.data(), kLen), 0);
}

// the client reads a prefix and a file from the same stream, across the initial 2 MiB window
TEST(QuicTransport, ClientCredit_ReadsPrefixThenFileLargerThanWindow) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();
    auto dst = make_tempfile();
    constexpr size_t len = 4 * 1024 * 1024 + 57;
    std::vector<uint8_t> data(1 + len);
    fill_pattern(data.data(), data.size());
    std::string server_err;
    std::jthread server([&] {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            uint8_t request;
            recv_exact(*t, &request, 1);
            send_exact(*t, data.data(), data.size());
            recv_exact(*t, &request, 1);
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    auto client = quic_connect("127.0.0.1", port);
    uint8_t byte = 1;
    send_exact(*client, &byte, 1);
    recv_exact(*client, &byte, 1);
    client->recv_file(dst.fd, 0, len);
    send_exact(*client, &byte, 1);
    server.join();
    ::close(listen_fd);

    ASSERT_TRUE(server_err.empty()) << server_err;
    EXPECT_EQ(byte, data[0]);
    std::vector<uint8_t> got(len);
    ASSERT_EQ(::pread(dst.fd, got.data(), len, 0), static_cast<ssize_t>(len));
    EXPECT_EQ(std::memcmp(got.data(), data.data() + 1, len), 0);
}

// ── Egress_ZcPathCarriesTransfer ──────────────────────────────────────────────
// the suite also runs as a whole with EMBR_QUIC_EGRESS=sendmsg: tests of the SEND_ZC path skip there
static bool sendmsg_mode() {
    const char* mode = std::getenv("EMBR_QUIC_EGRESS");
    return mode && std::string(mode) == "sendmsg";
}

TEST(QuicTransport, Egress_ZcPathCarriesTransfer) {
    if (sendmsg_mode()) { GTEST_SKIP() << "sendmsg mode"; }
    ScopedEnv egress("EMBR_QUIC_EGRESS", "zc"); // loopback copies every send: unset, the transfer would leave SEND_ZC
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();
    constexpr size_t kLen = 256 * 1024;

    auto src = make_tempfile();
    std::vector<uint8_t> pattern(kLen);
    fill_pattern(pattern.data(), kLen);
    ::write(src.fd, pattern.data(), kLen);
    auto dst = make_tempfile();
    ::ftruncate(dst.fd, static_cast<off_t>(kLen));

    std::string server_err;
    std::jthread server([listen_fd, &cert, dst_fd = dst.fd, &server_err]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            t->recv_file(dst_fd, 0, kLen);
            const uint8_t ack = 1;
            send_exact(*t, &ack, 1);
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    auto client = quic_connect("127.0.0.1", port);
    client->send_file(src.fd, 0, kLen);
    uint8_t ack = 0;
    recv_exact(*client, &ack, 1);
    server.join();
    ::close(listen_fd);

    EXPECT_TRUE(server_err.empty()) << server_err;
    auto* qt = dynamic_cast<QuicTransport*>(client.get());
    ASSERT_NE(qt, nullptr);
    ASSERT_NE(qt->zc_egress(), nullptr) << "io_uring unavailable: run with EMBR_QUIC_EGRESS=sendmsg";
    const auto& st = qt->zc_egress()->stats();
    EXPECT_GT(st.sends, 0u);
    EXPECT_EQ(st.errors, 0u);
    EXPECT_EQ(qt->zc_egress()->error(), 0);

    std::vector<uint8_t> src_buf(kLen), dst_buf(kLen);
    ::pread(src.fd, src_buf.data(), kLen, 0);
    ::pread(dst.fd, dst_buf.data(), kLen, 0);
    EXPECT_EQ(std::memcmp(src_buf.data(), dst_buf.data(), kLen), 0);
}

// ── Gso ───────────────────────────────────────────────────────────────────────
// one send_file over a fresh connection, reporting the sender's packet and send counts
// and the receiver's packet and read counts, and what the receiver itself sent (its ACKs)
struct GsoRun {
    bool gso{false};
    QuicTransport::SendStats send;
    bool sender_zc{false}; // the sender had a SEND_ZC egress
    ZcEgress::Stats sender_zc_stats;
    bool gro{false};
    QuicTransport::RecvStats recv;
    QuicTransport::SendStats receiver_send;
    bool receiver_zc{false}; // the receiver had a SEND_ZC egress
    ZcEgress::Stats receiver_zc_stats;
    bool intact{false};
    std::string server_err;
};

static GsoRun run_gso_transfer(const size_t kLen = 1024 * 1024) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    auto src = make_tempfile();
    std::vector<uint8_t> pattern(kLen);
    fill_pattern(pattern.data(), kLen);
    ::write(src.fd, pattern.data(), kLen);
    auto dst = make_tempfile();
    ::ftruncate(dst.fd, static_cast<off_t>(kLen));

    GsoRun run;
    std::jthread server([listen_fd, &cert, dst_fd = dst.fd, &run, kLen]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            t->recv_file(dst_fd, 0, kLen);
            const uint8_t ack = 1;
            send_exact(*t, &ack, 1);
            const auto* server_qt = dynamic_cast<QuicTransport*>(t.get());
            run.gro = server_qt->gro();
            run.recv = server_qt->recv_stats();
            run.receiver_send = server_qt->send_stats();
            if (const ZcEgress* zc = server_qt->zc_egress()) {
                run.receiver_zc = true;
                run.receiver_zc_stats = zc->stats();
            }
        } catch (const std::exception& e) {
            run.server_err = e.what();
        }
    });

    auto client = quic_connect("127.0.0.1", port);
    client->send_file(src.fd, 0, kLen);
    uint8_t ack = 0;
    recv_exact(*client, &ack, 1);
    server.join();
    ::close(listen_fd);

    const auto* qt = dynamic_cast<QuicTransport*>(client.get());
    run.gso = qt->gso();
    run.send = qt->send_stats();
    if (const ZcEgress* zc = qt->zc_egress()) {
        run.sender_zc = true;
        run.sender_zc_stats = zc->stats();
    }
    std::vector<uint8_t> got(kLen);
    ::pread(dst.fd, got.data(), kLen, 0);
    run.intact = std::memcmp(pattern.data(), got.data(), kLen) == 0;
    return run;
}

#ifdef EMBR_CHECK_QUIC_RETRY
// run_gso_transfer sends on the test thread. Its peer has its own thread.
struct RetryCheck {
    static thread_local RetryCheck* active;
    ngtcp2_conn* connection{};
    int64_t stream{-1};
    ngtcp2_vec pending{};
    size_t zeros{};
    size_t retries{};
    RetryCheck() { active = this; }
    ~RetryCheck() { active = nullptr; }
};
thread_local RetryCheck* RetryCheck::active = nullptr;

extern "C" decltype(ngtcp2_conn_writev_stream_versioned) __real_ngtcp2_conn_writev_stream_versioned;
extern "C" ngtcp2_ssize __wrap_ngtcp2_conn_writev_stream_versioned(
    ngtcp2_conn* conn, ngtcp2_path* path, int version, ngtcp2_pkt_info* info,
    uint8_t* dest, size_t capacity, ngtcp2_ssize* accepted, uint32_t flags,
    int64_t stream, const ngtcp2_vec* data, size_t count, ngtcp2_tstamp now) {
    auto* check = RetryCheck::active;
    const bool offered = stream >= 0 && count == 1 && data && data->len;
    if (check && check->pending.len) {
        if (offered && conn == check->connection && stream == check->stream &&
            data->base == check->pending.base && data->len == check->pending.len) {
            ++check->retries;
        }
        check->pending = {};
    }
    const auto written = __real_ngtcp2_conn_writev_stream_versioned(
        conn, path, version, info, dest, capacity, accepted, flags, stream, data, count, now);
    if (check && offered && written == 0) {
        ++check->zeros;
        check->connection = conn;
        check->stream = stream;
        check->pending = *data;
    }
    return written;
}

TEST(QuicTransport, ZeroWrite_RetriesPendingStreamBeforeDrain) {
    RetryCheck check;
    const auto run = run_gso_transfer();
    ASSERT_TRUE(run.server_err.empty()) << run.server_err;
    ASSERT_TRUE(run.intact);
    ASSERT_GT(check.zeros, 0u) << "This transfer did not exercise a zero return";
    EXPECT_EQ(check.retries, check.zeros);
}
#endif

// skipped when the suite runs with EMBR_QUIC_GSO=0 or the kernel has no UDP_SEGMENT
TEST(QuicTransport, Gso_BatchesPacketsIntoFewerSends) {
    const GsoRun run = run_gso_transfer();
    EXPECT_TRUE(run.server_err.empty()) << run.server_err;
    EXPECT_TRUE(run.intact);
    if (!run.gso) { GTEST_SKIP() << "GSO off"; }
    EXPECT_GT(run.send.datagrams, run.send.sends);
}

TEST(QuicTransport, Gso_SwitchedOffSendsOnePacketPerSend) {
    const char* prev = std::getenv("EMBR_QUIC_GSO");
    const bool had = prev != nullptr;
    const std::string saved = had ? prev : "";
    ::setenv("EMBR_QUIC_GSO", "0", 1);
    const GsoRun run = run_gso_transfer();
    if (had) { ::setenv("EMBR_QUIC_GSO", saved.c_str(), 1); } else { ::unsetenv("EMBR_QUIC_GSO"); }

    EXPECT_TRUE(run.server_err.empty()) << run.server_err;
    EXPECT_TRUE(run.intact);
    EXPECT_FALSE(run.gso);
    EXPECT_EQ(run.send.datagrams, run.send.sends);
}

// EMBR_QUIC_GSO_SEGS lowers the packets in one send; it cannot raise them past what a UDP send carries
TEST(QuicTransport, Gso_PacketsPerSendFollowTheSwitch) {
    for (const auto& [value, cap] : {std::pair{"4", 4u}, std::pair{"16", 16u}, std::pair{"1000", QUIC_GSO_SEGS}}) {
        ScopedEnv segs("EMBR_QUIC_GSO_SEGS", value);
        const GsoRun run = run_gso_transfer();
        EXPECT_TRUE(run.server_err.empty()) << run.server_err;
        EXPECT_TRUE(run.intact) << value;
        if (!run.gso) { GTEST_SKIP() << "GSO off"; }
        EXPECT_LE(run.send.largest, cap) << value;
        EXPECT_GT(run.send.largest, std::min(cap, 16u) / 2) << value; // the cap is used, not only allowed
    }
}

// ── Egress: which sends go through SEND_ZC ────────────────────────────────────
// the receiver of a file sends ACKs: they are copied by sendmsg and it never waits for a slot
TEST(QuicTransport, Egress_ShortSendsAreCopied) {
    if (sendmsg_mode()) { GTEST_SKIP() << "sendmsg mode"; }
    ScopedEnv egress("EMBR_QUIC_EGRESS", "auto");
    const GsoRun run = run_gso_transfer();
    EXPECT_TRUE(run.server_err.empty()) << run.server_err;
    EXPECT_TRUE(run.intact);
    if (!run.receiver_zc) { GTEST_SKIP() << "no SEND_ZC here"; }
    EXPECT_GT(run.receiver_send.by_sendmsg, 0u);
    EXPECT_EQ(run.receiver_send.by_sendmsg + run.receiver_zc_stats.sends, run.receiver_send.sends);
    EXPECT_EQ(run.receiver_zc_stats.waits, 0u);
}

// loopback copies every SEND_ZC send: after the first few the sender finishes the transfer on sendmsg
TEST(QuicTransport, Egress_LeavesZcWhenTheKernelCopiesEverySend) {
    if (sendmsg_mode()) { GTEST_SKIP() << "sendmsg mode"; }
    ScopedEnv egress("EMBR_QUIC_EGRESS", "auto");
    const GsoRun run = run_gso_transfer(8 * 1024 * 1024);
    EXPECT_TRUE(run.server_err.empty()) << run.server_err;
    EXPECT_TRUE(run.intact);
    if (!run.sender_zc) { GTEST_SKIP() << "no SEND_ZC here"; }
    const auto& zc = run.sender_zc_stats;
    if (zc.copied != zc.notifs) { GTEST_SKIP() << "this kernel does not copy on loopback"; }
    EXPECT_GE(zc.sends, QUIC_ZC_PROBE_SENDS);
    EXPECT_LE(zc.sends, QUIC_ZC_PROBE_SENDS + 2 * QUIC_ZC_SLOTS); // the probe, plus sends in flight around its end
    EXPECT_LT(zc.sends, run.send.sends / 2);
    EXPECT_EQ(run.send.by_sendmsg + zc.sends, run.send.sends);
}

// EMBR_QUIC_EGRESS=zc: every send of both ends through SEND_ZC, copied by the kernel or not
TEST(QuicTransport, Egress_ZcModePutsEverySendThroughZc) {
    if (sendmsg_mode()) { GTEST_SKIP() << "sendmsg mode"; }
    ScopedEnv egress("EMBR_QUIC_EGRESS", "zc");
    const GsoRun run = run_gso_transfer();
    EXPECT_TRUE(run.server_err.empty()) << run.server_err;
    EXPECT_TRUE(run.intact);
    if (!run.receiver_zc || !run.sender_zc) { GTEST_SKIP() << "no SEND_ZC here"; }
    EXPECT_EQ(run.receiver_send.by_sendmsg, 0u);
    EXPECT_EQ(run.receiver_zc_stats.sends, run.receiver_send.sends);
    EXPECT_EQ(run.send.by_sendmsg, 0u);
    EXPECT_EQ(run.sender_zc_stats.sends, run.send.sends);
}

// EMBR_QUIC_EGRESS=uring-copy: every send of both ends through the ring as a plain SEND, none by SEND_ZC
TEST(QuicTransport, Egress_UringCopyModeSendsThroughTheRingWithoutNotifs) {
    if (sendmsg_mode()) { GTEST_SKIP() << "sendmsg mode"; }
    ScopedEnv egress("EMBR_QUIC_EGRESS", "uring-copy");
    const GsoRun run = run_gso_transfer();
    EXPECT_TRUE(run.server_err.empty()) << run.server_err;
    EXPECT_TRUE(run.intact);
    if (!run.receiver_zc || !run.sender_zc) { GTEST_SKIP() << "no io_uring egress here"; }
    EXPECT_EQ(run.send.by_sendmsg, 0u);
    EXPECT_EQ(run.sender_zc_stats.sends, run.send.sends);
    EXPECT_GT(run.sender_zc_stats.completed, 0u);
    EXPECT_EQ(run.sender_zc_stats.notifs, 0u);
    EXPECT_EQ(run.sender_zc_stats.more, 0u);
    EXPECT_EQ(run.sender_zc_stats.fixed, 0u);
    EXPECT_EQ(run.receiver_send.by_sendmsg, 0u);
    EXPECT_EQ(run.receiver_zc_stats.notifs, 0u);
}

// EMBR_QUIC_EGRESS=pool-sendmsg: every send built in a pool slot and sent by sendmsg, with no ring
TEST(QuicTransport, Egress_PoolSendmsgModeSendsEveryBatchFromThePool) {
    if (sendmsg_mode()) { GTEST_SKIP() << "sendmsg mode"; }
    ScopedEnv egress("EMBR_QUIC_EGRESS", "pool-sendmsg");
    ScopedEnv order("EMBR_QUIC_SLOT_ORDER", "rr");
    const GsoRun run = run_gso_transfer();
    EXPECT_TRUE(run.server_err.empty()) << run.server_err;
    EXPECT_TRUE(run.intact);
    ASSERT_TRUE(run.sender_zc); // the pool needs no ring, so it is always there
    EXPECT_EQ(run.send.by_sendmsg, 0u);
    EXPECT_EQ(run.sender_zc_stats.sends, run.send.sends);
    EXPECT_EQ(run.sender_zc_stats.completed, run.send.sends);
    EXPECT_EQ(run.sender_zc_stats.notifs, 0u);
    EXPECT_EQ(run.sender_zc_stats.submit_calls, 0u);
    EXPECT_EQ(run.sender_zc_stats.peak_inflight, 1u);
}

// ── Socket buffers ────────────────────────────────────────────────────────────
// a request within the kernel's ceiling is granted; one beyond it comes back as the ceiling
TEST(QuicSocket, BuffersReportWhatTheKernelGranted) {
    const auto ceiling_of = [](const char* path) { long value = 0; std::ifstream(path) >> value; return value; };
    const long ceiling = std::min(ceiling_of("/proc/sys/net/core/rmem_max"),
                                  ceiling_of("/proc/sys/net/core/wmem_max"));
    ASSERT_GT(ceiling, 0);

    const int fd = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    ASSERT_GE(fd, 0);
    const int within = 65536;
    EXPECT_GE(set_socket_buffers(fd, within), within);
    const int beyond = 1 << 29;
    if (ceiling < beyond) { EXPECT_EQ(set_socket_buffers(fd, beyond), ceiling); }
    ::close(fd);
}

// ngtcp2 starts at 1200 bytes; the 1350-byte probe must lift data packets to the buffer size
TEST(QuicTransport, Pmtud_GrowsPacketsToBufferSize) {
    const GsoRun run = run_gso_transfer();
    EXPECT_TRUE(run.server_err.empty()) << run.server_err;
    EXPECT_TRUE(run.intact);
    ASSERT_GT(run.send.datagrams, 0u);
    EXPECT_GT(run.send.bytes / run.send.datagrams, 1280u); // 1200 at most if the size never grew
}

// ── Gro ───────────────────────────────────────────────────────────────────────
// loopback hands a GSO batch to a UDP_GRO socket whole, so the receiver sees more packets than reads
// skipped when the suite runs with GSO or GRO off, or the kernel has no UDP_GRO
TEST(QuicTransport, Gro_ReadsSeveralPacketsPerRecvmsg) {
    const GsoRun run = run_gso_transfer();
    EXPECT_TRUE(run.server_err.empty()) << run.server_err;
    EXPECT_TRUE(run.intact);
    if (!run.gso || !run.gro) { GTEST_SKIP() << "GSO or GRO off"; }
    EXPECT_GT(run.recv.datagrams, run.recv.reads);
}

TEST(QuicTransport, Gro_SwitchedOffReadsOnePacketPerRecvmsg) {
    const char* prev = std::getenv("EMBR_QUIC_GRO");
    const bool had = prev != nullptr;
    const std::string saved = had ? prev : "";
    ::setenv("EMBR_QUIC_GRO", "0", 1);
    const GsoRun run = run_gso_transfer();
    if (had) { ::setenv("EMBR_QUIC_GRO", saved.c_str(), 1); } else { ::unsetenv("EMBR_QUIC_GRO"); }

    EXPECT_TRUE(run.server_err.empty()) << run.server_err;
    EXPECT_TRUE(run.intact);
    EXPECT_FALSE(run.gro);
    EXPECT_EQ(run.recv.datagrams, run.recv.reads);
}

// ── SendFile_RecvFile_UnalignedOffset ─────────────────────────────────────────

TEST(QuicTransport, SendFile_RecvFile_UnalignedOffset) {
    auto cert = make_temp_cert();
    auto [listen_fd, port] = make_quic_listener();

    constexpr size_t kOff = 1000;   // not page-aligned: exercises the mmap delta
    constexpr size_t kLen = 65537;  // not a power of two: last-chunk edge

    auto src = make_tempfile();
    std::vector<uint8_t> pattern(kLen);
    fill_pattern(pattern.data(), kLen);
    ::pwrite(src.fd, pattern.data(), kLen, kOff);

    auto dst = make_tempfile();
    ::ftruncate(dst.fd, static_cast<off_t>(kOff + kLen));

    std::string server_err;

    std::jthread server([listen_fd, &cert, dst_fd = dst.fd, &server_err]() {
        try {
            auto t = quic_accept(listen_fd, cert.cert_path, cert.key_path);
            t->recv_file(dst_fd, kOff, kLen);
            const uint8_t ack = 1;
            send_exact(*t, &ack, 1);
        } catch (const std::exception& e) {
            server_err = e.what();
        }
    });

    auto client = quic_connect("127.0.0.1", port);
    client->send_file(src.fd, kOff, kLen);

    uint8_t ack = 0;
    recv_exact(*client, &ack, 1);

    server.join();
    ::close(listen_fd);

    EXPECT_TRUE(server_err.empty()) << server_err;

    std::vector<uint8_t> src_buf(kLen), dst_buf(kLen);
    ::pread(src.fd, src_buf.data(), kLen, kOff);
    ::pread(dst.fd, dst_buf.data(), kLen, kOff);
    EXPECT_EQ(std::memcmp(src_buf.data(), dst_buf.data(), kLen), 0);
}
