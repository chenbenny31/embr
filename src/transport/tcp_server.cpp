//
// Created by benny on 3/1/26.
//

#include "tcp_server.hpp"
#include "tcp_transport.hpp"
#include "util/transfer_stats.hpp"
#include <arpa/inet.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <unistd.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <cerrno>
#include <memory>

SocketFd tcp_listen(uint16_t port) {
    // reject a bad experiment setting before advertising a token
    (void)TcpSendBuffer::growth_enabled(std::getenv("EMBR_TCP_SNDBUF"));
    int fd = ::socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        throw std::runtime_error(std::string("tcp_listen: socket() failed: ") + strerror(errno));
    }

    int opt = 1;
    ::setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(port);

    if (::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) {
        ::close(fd);
        throw std::runtime_error(std::string("tcp_listen: bind() failed: ") + strerror(errno));
    }
    if (::listen(fd, SOMAXCONN) < 0) {
        ::close(fd);
        throw std::runtime_error(std::string("tcp_listen: listen() failed: ") + strerror(errno));
    }
    return SocketFd(fd);
}

std::unique_ptr<Transport> tcp_accept(int listen_fd) {
    const bool grow = TcpSendBuffer::growth_enabled(std::getenv("EMBR_TCP_SNDBUF"));
    int fd = ::accept(listen_fd, nullptr, nullptr);
    if (fd < 0) {
        throw std::runtime_error(std::string("tcp_accept: accept() failed: ") + strerror(errno));
    }

    // TCP_NODELAY always on
    ::setsockopt(fd, IPPROTO_TCP, TCP_NODELAY,
                 &TcpTransport::NODELAY_ON, sizeof(TcpTransport::NODELAY_ON));
    if (transfer_stats_enabled()) {
        std::fprintf(stderr, "[tcp] phase=accept sndbuf_policy=%s\n", grow ? "grow" : "linux");
    }
    return std::unique_ptr<Transport>(new TcpTransport(SocketFd{fd}, grow));
}

std::unique_ptr<Transport> tcp_from_fd(SocketFd fd) {
    // caller need pre-configure the socket (SO_SNDBUF, TCP_NODELAY...)
    return std::unique_ptr<Transport>(new TcpTransport(std::move(fd)));
}
