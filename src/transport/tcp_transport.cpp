//
// Created by benny on 3/14/26.
//

#include "tcp_transport.hpp"
#include "util/constants.hpp"
#include "util/exact_io.hpp"
#include "util/transfer_stats.hpp"
#include <linux/sock_diag.h>
#include <linux/socket.h>
#include <linux/tcp.h>
#include <netinet/in.h>
#include <sys/mman.h>
#include <sys/sendfile.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>
#include <fcntl.h> // ::splice, SPLICE_F_MOVE, requires _GNU_SOURCE
#include <bit>
#include <fstream>
#include <iostream>
#include <cerrno>
#include <cstring>
#include <cstdint>
#include <stdexcept>

bool TcpSendBuffer::growth_enabled(const char* policy) {
    if (!policy || std::strcmp(policy, "linux") == 0) { return false; }
    if (std::strcmp(policy, "grow") == 0) { return true; }
    throw std::runtime_error("EMBR_TCP_SNDBUF must be linux or grow");
}

bool TcpSendBuffer::constrained(const Sample& s) {
    // Look for data already in flight with room in both TCP windows.
    // Rising RTT, a backlog of unsent bytes or recovery can explain a full buffer.
    const bool ready = s.capacity && s.capacity < LIMIT && s.queued >= s.capacity / 2 &&
                       s.cwnd > s.capacity && s.peer_window > s.capacity &&
                       !s.unsent && !s.retrans && s.min_rtt_us && s.min_rtt_us != UINT32_MAX &&
                       s.rtt_us && 4ULL * s.rtt_us <= 5ULL * s.min_rtt_us;
    const bool repeated = ready && previous_ == s.capacity;
    previous_ = ready ? s.capacity : 0;
    if (!repeated) { return false; }
    // Avoid growing a queue on a busy link. Require enough bytes delivered
    // per minimum RTT to fill at least two thirds of the current buffer.
    const uint64_t interval = 3ULL * s.min_rtt_us;
    return s.delivery_bytes_per_sec >= (2'000'000ULL * s.capacity + interval - 1) / interval;
}

int TcpSendBuffer::request(uint32_t capacity, uint32_t ceiling, uint32_t wmem_max) {
    if (!capacity || capacity != ceiling || capacity >= LIMIT) { return 0; }
    // Linux doubles SO_SNDBUF after silently clamping it to wmem_max.
    // A clamped request could shrink the socket and disable autotuning.
    // Request half the next power of two, e.g. 8 MiB for a 12 MiB socket.
    static_assert(std::has_single_bit(LIMIT));
    const uint32_t bytes = std::bit_floor(capacity);
    return bytes <= wmem_max ? static_cast<int>(bytes) : 0;
}

TcpTransport::TcpTransport(SocketFd fd, bool tune_send)
    : fd_(std::move(fd)), stats_(transfer_stats_enabled()), tune_send_(tune_send) {}

TcpTransport::~TcpTransport() {
    if (stats_) { sample_tcp("close"); }
    if (pipe_rd_ >= 0) { ::close(pipe_rd_); }
    if (pipe_wr_ >= 0) { ::close(pipe_wr_); }
}

void TcpTransport::grow_send_buffer(uint32_t capacity) {
    if (!send_ceiling_) {
        // Respect SO_SNDBUF inherited from a configured listening socket.
#if defined(SO_BUF_LOCK) && defined(SOCK_SNDBUF_LOCK)
        int locks = 0;
        socklen_t size = sizeof(locks);
        if (::getsockopt(fd_.get(), SOL_SOCKET, SO_BUF_LOCK, &locks, &size) != 0 ||
            (locks & SOCK_SNDBUF_LOCK)) {
            tune_send_ = false;
            return;
        }
#else
        tune_send_ = false;
        return;
#endif
        // Let Linux reach its own ceiling before taking over this socket.
        uint32_t minimum, initial;
        if (!(std::ifstream("/proc/sys/net/ipv4/tcp_wmem") >> minimum >> initial >> send_ceiling_) ||
            !send_ceiling_ || send_ceiling_ >= TcpSendBuffer::LIMIT) {
            tune_send_ = false;
            return;
        }
    }
    if (capacity < send_ceiling_) { return; }

    // Stop checking if the host disallows growth or the grant is unexpected.
    tune_send_ = false;
    uint32_t max_request;
    if (!(std::ifstream("/proc/sys/net/core/wmem_max") >> max_request)) { return; }
    const int bytes = TcpSendBuffer::request(capacity, send_ceiling_, max_request);
    if (!bytes || ::setsockopt(fd_.get(), SOL_SOCKET, SO_SNDBUF, &bytes, sizeof(bytes)) != 0) { return; }

    int granted = 0;
    socklen_t size = sizeof(granted);
    if (::getsockopt(fd_.get(), SOL_SOCKET, SO_SNDBUF, &granted, &size) != 0) { return; }
    if (stats_) {
        std::fprintf(stderr, "[tcp] phase=send_buffer bytes=%llu sndbuf=%u new_sndbuf=%d\n",
                     static_cast<unsigned long long>(file_bytes_), capacity, granted);
    }
    if (granted == 2 * bytes) {
        send_ceiling_ = granted;
        tune_send_ = send_ceiling_ < TcpSendBuffer::LIMIT;
    }
}

void TcpTransport::sample_tcp(const char* phase, bool check_send) {
    tcp_info info{};
    socklen_t len = sizeof(info);
    if (::getsockopt(fd_.get(), IPPROTO_TCP, TCP_INFO, &info, &len) != 0) {
        tune_send_ = false;
        return;
    }
    const bool has_window = len >= offsetof(tcp_info, tcpi_snd_wnd) + sizeof(info.tcpi_snd_wnd);
    uint32_t mem[SK_MEMINFO_WMEM_QUEUED + 1]{};
    socklen_t size = sizeof(mem);
    const bool has_memory = ::getsockopt(fd_.get(), SOL_SOCKET, SO_MEMINFO, mem, &size) == 0 &&
                            size == sizeof(mem);

    if (phase) {
        std::fprintf(stderr, "[tcp] phase=%s bytes=%llu srtt_us=%u cwnd_segments=%u mss=%u"
                     " pmtu=%u total_retrans=%u", phase, static_cast<unsigned long long>(file_bytes_),
                     info.tcpi_rtt, info.tcpi_snd_cwnd, info.tcpi_snd_mss, info.tcpi_pmtu,
                     info.tcpi_total_retrans);
        if (len >= offsetof(tcp_info, tcpi_sndbuf_limited) + sizeof(info.tcpi_sndbuf_limited)) {
            std::fprintf(stderr, " rwnd_limited_us=%llu sndbuf_limited_us=%llu",
                         info.tcpi_rwnd_limited, info.tcpi_sndbuf_limited);
        }
        if (has_window) {
            std::fprintf(stderr, " min_rtt_us=%u snd_wnd=%u notsent=%u delivery_bytes_per_sec=%llu",
                         info.tcpi_min_rtt, info.tcpi_snd_wnd, info.tcpi_notsent_bytes,
                         info.tcpi_delivery_rate);
        }
        if (has_memory) {
            std::fprintf(stderr, " sndbuf=%u wmem_queued=%u",
                         mem[SK_MEMINFO_SNDBUF], mem[SK_MEMINFO_WMEM_QUEUED]);
        }
        std::fputc('\n', stderr);
    }

    if (!check_send) { return; }
    const uint32_t capacity = mem[SK_MEMINFO_SNDBUF];
    if (!has_window || !has_memory || capacity >= TcpSendBuffer::LIMIT) {
        tune_send_ = false;
        return;
    }
    const TcpSendBuffer::Sample sample{
        .capacity = capacity,
        .queued = mem[SK_MEMINFO_WMEM_QUEUED],
        .cwnd = static_cast<uint64_t>(info.tcpi_snd_cwnd) * info.tcpi_snd_mss,
        .peer_window = info.tcpi_snd_wnd,
        .unsent = info.tcpi_notsent_bytes,
        .retrans = info.tcpi_retrans,
        .rtt_us = info.tcpi_rtt,
        .min_rtt_us = info.tcpi_min_rtt,
        .delivery_bytes_per_sec = info.tcpi_delivery_rate,
    };
    if (send_buffer_.constrained(sample)) { grow_send_buffer(capacity); }
}

void TcpTransport::record_file_bytes(size_t len, bool sending) {
    const auto before = file_bytes_;
    file_bytes_ += len;
    const auto crossed = [&](uint64_t interval) {
        return before / interval != file_bytes_ / interval;
    };
    const bool check_send = sending && tune_send_ && crossed(8 * 1024 * 1024);
    const bool report = stats_ && crossed(16 * 1024 * 1024);
    if (check_send || report) { sample_tcp(report ? "progress" : nullptr, check_send); }
}

// --- Control plane ---
ssize_t TcpTransport::send(const uint8_t* buf, size_t len) {
    return ::send(fd_.get(), buf, len, MSG_NOSIGNAL);
}

ssize_t TcpTransport::recv(uint8_t* buf, size_t len) {
    return ::recv(fd_.get(), buf, len, 0);
}

// --- Data plane ---
// send_file: sendfile() - page cache -> socket buffer, zero copy
// SIGPIPE must be ignored process-wide (in main.cpp)
// sendfile() has no MSG_NOSIGNAL equivalent; peer reset raises SIGPIPE before EPIPE
void TcpTransport::send_file(int file_fd, uint64_t offset, size_t len) {
    size_t remain = len;
    while (remain > 0) { // send
        off_t off = static_cast<off_t>(offset);
        ssize_t sent = ::sendfile(fd_.get(), file_fd, &off, remain);
        if (sent < 0) {
            if (errno == EINTR) { continue; } // retry on signal interrupt
            throw std::runtime_error(
                std::string("TcpTransport::send_file: sendfile failed: ") +
                std::strerror(errno));
        }
        if (sent == 0) {
            // SIGPIPE ignored, sent == 0 is near-dead but handle defensively
            throw std::runtime_error("TcpTransport::send_file: connection closed");
        }
        offset += static_cast<size_t>(sent);
        remain -= static_cast<size_t>(sent);
    }
    if (stats_ || tune_send_) { record_file_bytes(len, true); }
}

// recv_file: splice() socket -> pipe -> file, zero user-space copy
// pipe is lazily initialized on first call, reused across chunks
void TcpTransport::recv_file(int file_fd, uint64_t offset, size_t len) {
    // lazy pipe init: one pipe per TcpTransport instance
    if (pipe_rd_ < 0) {
        int pipefd[2];
        if (::pipe(pipefd) < 0) {
            throw std::runtime_error(std::string("TcpTransport::recv_file: pipe failed: ") +
                                     std::strerror(errno));
        }
        pipe_rd_ = pipefd[0];
        pipe_wr_ = pipefd[1];

        const int granted = ::fcntl(pipe_wr_, F_SETPIPE_SZ, static_cast<int>(CHUNK_SIZE));
    }

    off_t file_offset = static_cast<off_t>(offset);
    size_t remain = len;

    while (remain > 0) {
        // splice socket -> pipe
        ssize_t spliced = ::splice(fd_.get(), nullptr,
                                   pipe_wr_, nullptr,
                                   remain,
                                   SPLICE_F_MOVE);
        if (spliced == 0) {
            throw std::runtime_error("TcpTransport::recv_file: connection closed");
        }
        if (spliced < 0) {
            if (errno == EINTR) { continue; }
            throw std::runtime_error(std::string("TcpTransport::recv_file: socket->pipe failed: ") +
                                     std::strerror(errno));
        }

        // splice pipe -> file at file_offset
        size_t remain_pipe = static_cast<size_t>(spliced);
        while (remain_pipe > 0) {
            ssize_t written = ::splice(pipe_rd_, nullptr,
                                       file_fd, &file_offset,
                                       remain_pipe,
                                       SPLICE_F_MOVE);
            if (written == 0) {
                throw std::runtime_error(std::string("TcpTransport::recv_file: pipe->file EOF"));
            }
            if (written < 0) {
                if (errno == EINTR) { continue; }
                throw std::runtime_error(std::string("TcpTransport::recv_file: pipe->file failed: ") +
                                         std::strerror(errno));
            }
            remain_pipe -= static_cast<size_t>(written);
        }

        remain -= static_cast<size_t>(spliced);
    }
    if (stats_) { record_file_bytes(len, false); }
}