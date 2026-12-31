//
// Created by benny on 3/14/26.
//

#pragma once

#include "transport.hpp"
#include "util/socket_fd.hpp"
#include <memory>
#include <string>
#include <unistd.h>

// Effective socket sizes and windows are in bytes.
class TcpSendBuffer {
public:
    struct Sample {
        uint32_t capacity, queued;
        uint64_t cwnd;
        uint32_t peer_window, unsent, retrans;
        uint32_t rtt_us, min_rtt_us;
        uint64_t delivery_bytes_per_sec;
    };

    static constexpr uint32_t LIMIT = 32 * 1024 * 1024;
    static bool growth_enabled(const char* policy);
    bool constrained(const Sample& s);
    static int request(uint32_t capacity, uint32_t ceiling, uint32_t wmem_max);

private:
    uint32_t previous_{0};
};

// TCP implementation of Transport
// construct only via factories: tcp_connect, tcp_accept, tcp_from_fd
//
// send_file: sendfile() - page cache -> socket, 0 copy
// recv_file: splice() socket -> pipe -> file, 0 copy
//            pipe lazily init, reused across chunks
// SIGPIPE: sendfile() has no MSG_NOSIGNAL equivalent, set signal(SIGPIPE, SIG_IGN) before transfer
class TcpTransport final : public Transport {
public:
    // TCP_NODELAY: disable Nagle, prevents CHUNK_REQ control msg coalescing
    static constexpr int NODELAY_ON = 1;

    ssize_t send(const uint8_t* buf, size_t len) override;
    ssize_t recv(uint8_t* buf, size_t len) override;
    void send_file(int file_fd, uint64_t offset, size_t len) override;
    void recv_file(int file_fd, uint64_t offset, size_t len) override;

    ~TcpTransport() override;

private:
    explicit TcpTransport(SocketFd fd, bool tune_send = false);
    SocketFd fd_;
    const bool stats_;
    bool tune_send_;
    TcpSendBuffer send_buffer_;
    uint32_t send_ceiling_{0};
    uint64_t file_bytes_{0};
    void grow_send_buffer(uint32_t capacity);
    void sample_tcp(const char* phase, bool check_send = false);
    void record_file_bytes(size_t len, bool sending);

    friend std::unique_ptr<Transport> tcp_connect(const std::string& host, uint16_t port);
    friend std::unique_ptr<Transport> tcp_accept(int listen_fd);
    friend std::unique_ptr<Transport> tcp_from_fd(SocketFd fd);

    int pipe_rd_ = -1;
    int pipe_wr_ = -1;
};