//
// Created by benny on 9/5/26.
//

#include "transport/quic_egress.hpp"
#include <gtest/gtest.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <ctime>
#include <set>
#include <thread>
#include <stdexcept>
#include <vector>

namespace {

constexpr size_t kSlot = 1350;

uint64_t now_ns() {
    timespec ts{};
    ::clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<uint64_t>(ts.tv_sec) * 1'000'000'000ULL + static_cast<uint64_t>(ts.tv_nsec);
}

struct UdpPair {
    int a{-1}, b{-1};
    ~UdpPair() { if (a >= 0) ::close(a); if (b >= 0) ::close(b); }
};

// two loopback UDP sockets connected to each other, so send() semantics apply
UdpPair make_pair() {
    UdpPair p;
    sockaddr_in addr[2]{};
    int fds[2];
    for (int i = 0; i < 2; ++i) {
        fds[i] = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (fds[i] < 0) { throw std::runtime_error("socket() failed"); }
        sockaddr_in bind_addr{};
        bind_addr.sin_family = AF_INET;
        bind_addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        bind_addr.sin_port = 0;
        if (::bind(fds[i], reinterpret_cast<sockaddr*>(&bind_addr), sizeof(bind_addr)) < 0) {
            throw std::runtime_error("bind() failed");
        }
        socklen_t len = sizeof(addr[i]);
        ::getsockname(fds[i], reinterpret_cast<sockaddr*>(&addr[i]), &len);
    }
    if (::connect(fds[0], reinterpret_cast<sockaddr*>(&addr[1]), sizeof(addr[1])) < 0 ||
        ::connect(fds[1], reinterpret_cast<sockaddr*>(&addr[0]), sizeof(addr[0])) < 0) {
        throw std::runtime_error("connect() failed");
    }
    timeval tv{2, 0};
    ::setsockopt(fds[1], SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    const int rcv = 4 * 1024 * 1024; // the test batches sends; a real peer drains as it goes
    ::setsockopt(fds[1], SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv));
    p.a = fds[0]; p.b = fds[1];
    return p;
}

size_t len_for(unsigned k) { return 8 + (k * 37) % (kSlot - 8); } // varied, never above the slot

void fill(uint8_t* p, unsigned k, size_t n) {
    for (size_t i = 0; i < n; ++i) { p[i] = static_cast<uint8_t>((k + i) & 0xff); }
    p[0] = static_cast<uint8_t>(k >> 24); p[1] = static_cast<uint8_t>(k >> 16);
    p[2] = static_cast<uint8_t>(k >> 8);  p[3] = static_cast<uint8_t>(k);
}

unsigned key_of(const uint8_t* p) {
    return (static_cast<unsigned>(p[0]) << 24) | (static_cast<unsigned>(p[1]) << 16) |
           (static_cast<unsigned>(p[2]) << 8) | static_cast<unsigned>(p[3]);
}

// receive exactly n datagrams; returns the set of keys seen, checking each body
std::set<unsigned> receive_all(int fd, unsigned n) {
    std::set<unsigned> seen;
    std::vector<uint8_t> buf(kSlot + 1);
    while (seen.size() < n) {
        const ssize_t got = ::recv(fd, buf.data(), buf.size(), 0);
        if (got < 0) { break; } // timeout
        const unsigned k = key_of(buf.data());
        EXPECT_EQ(static_cast<size_t>(got), len_for(k)) << "datagram " << k;
        for (size_t i = 4; i < static_cast<size_t>(got); ++i) {
            if (buf[i] != static_cast<uint8_t>((k + i) & 0xff)) { ADD_FAILURE() << "body " << k; break; }
        }
        seen.insert(k);
    }
    return seen;
}

} // namespace

// more datagrams than slots: reserve() must block on completions and recycle
TEST(ZcEgress, SendsAllDatagramsAndReturnsSlots) {
    auto pair = make_pair();
    constexpr unsigned kSlots = 16, kN = 200;
    ZcEgress eg(pair.a, kSlot, kSlots);

    std::set<unsigned> seen;
    std::jthread receiver([&] { seen = receive_all(pair.b, kN); });

    for (unsigned k = 0; k < kN; ++k) {
        uint8_t* p = eg.reserve();
        const size_t n = len_for(k);
        fill(p, k, n);
        ASSERT_TRUE(eg.commit(n)) << "errno " << eg.error();
        if (k % 10 == 9) { eg.flush(); }
    }
    eg.flush();

    receiver.join();
    EXPECT_EQ(seen.size(), kN);

    EXPECT_TRUE(eg.drain(now_ns() + 2'000'000'000ULL));
    EXPECT_EQ(eg.inflight(), 0u);
    EXPECT_EQ(eg.error(), 0);

    const auto& st = eg.stats();
    EXPECT_EQ(st.sends, kN);
    EXPECT_EQ(st.notifs, kN);         // every accepted SEND_ZC gets its NOTIF
    EXPECT_LE(st.copied, st.notifs);  // loopback usually copies; that is reported, not hidden
    EXPECT_EQ(st.errors, 0u);
    EXPECT_EQ(st.completed, kN);
    EXPECT_EQ(st.more, st.notifs);    // drained: no promised NOTIF is outstanding
    if (eg.registered()) { EXPECT_EQ(st.fixed, kN); } // each send named the registered slab
}

// copying mode: the same slab and ring, a plain SEND; the slot returns on the send's one completion
TEST(ZcEgress, CopyingModeSendsWithoutNotifs) {
    auto pair = make_pair();
    constexpr unsigned kSlots = 16, kN = 200;
    ZcEgress eg(pair.a, kSlot, kSlots, EgressOp::uring_copy);

    std::set<unsigned> seen;
    std::jthread receiver([&] { seen = receive_all(pair.b, kN); });

    uint64_t bytes = 0;
    for (unsigned k = 0; k < kN; ++k) {
        uint8_t* p = eg.reserve();
        const size_t n = len_for(k);
        fill(p, k, n);
        ASSERT_TRUE(eg.commit(n)) << "errno " << eg.error();
        bytes += n;
        if (k % 10 == 9) { eg.flush(); }
    }
    eg.flush();

    receiver.join();
    EXPECT_EQ(seen.size(), kN);

    EXPECT_TRUE(eg.drain(now_ns() + 2'000'000'000ULL));
    EXPECT_EQ(eg.inflight(), 0u);
    EXPECT_EQ(eg.error(), 0);

    const auto& st = eg.stats();
    EXPECT_EQ(st.sends, kN);
    EXPECT_EQ(st.completed, kN);
    EXPECT_EQ(st.completed_bytes, bytes);
    EXPECT_EQ(st.notifs, 0u);
    EXPECT_EQ(st.more, 0u);
    EXPECT_EQ(st.fixed, 0u);
    EXPECT_EQ(st.errors, 0u);
}

TEST(ZcEgress, ReserveWithoutCommitReusesTheSlot) {
    auto pair = make_pair();
    ZcEgress eg(pair.a, kSlot, 4);
    uint8_t* p1 = eg.reserve();
    uint8_t* p2 = eg.reserve();
    EXPECT_EQ(p1, p2);
    EXPECT_EQ(eg.inflight(), 0u);
    fill(p1, 7, len_for(7));
    ASSERT_TRUE(eg.commit(len_for(7)));
    EXPECT_EQ(eg.inflight(), 1u);
    eg.flush();
    EXPECT_EQ(receive_all(pair.b, 1).count(7), 1u);
    EXPECT_TRUE(eg.drain(now_ns() + 2'000'000'000ULL));
    EXPECT_EQ(eg.inflight(), 0u);
}

TEST(ZcEgress, CommitRejectsBadLengths) {
    auto pair = make_pair();
    ZcEgress eg(pair.a, kSlot, 2);
    EXPECT_THROW(eg.commit(1), std::logic_error);      // nothing reserved
    eg.reserve();
    EXPECT_THROW(eg.commit(0), std::invalid_argument);
    EXPECT_THROW(eg.commit(kSlot + 1), std::invalid_argument);
}

// unflushed sends must still go out and complete when the pool is destroyed
TEST(ZcEgress, DestructorSubmitsAndDrains) {
    auto pair = make_pair();
    constexpr unsigned kN = 5;
    {
        ZcEgress eg(pair.a, kSlot, 8);
        for (unsigned k = 0; k < kN; ++k) {
            uint8_t* p = eg.reserve();
            fill(p, k, len_for(k));
            ASSERT_TRUE(eg.commit(len_for(k)));
        }
    } // no flush: the destructor drains
    EXPECT_EQ(receive_all(pair.b, kN).size(), kN);
}

// sendmsg from the pool: no ring, and the slot is free again as soon as the call returns
TEST(ZcEgress, PoolSendmsgSendsAndFreesEachSlotAtOnce) {
    auto pair = make_pair();
    constexpr unsigned kSlots = 16, kN = 200;
    ZcEgress eg(pair.a, kSlot, kSlots, EgressOp::sendmsg);
    EXPECT_EQ(eg.queue_depth(), 0u);

    std::set<unsigned> seen;
    std::jthread receiver([&] { seen = receive_all(pair.b, kN); });

    uint64_t bytes = 0;
    for (unsigned k = 0; k < kN; ++k) {
        uint8_t* p = eg.reserve();
        const size_t n = len_for(k);
        fill(p, k, n);
        ASSERT_TRUE(eg.commit(n)) << "errno " << eg.error();
        EXPECT_EQ(eg.inflight(), 0u);
        bytes += n;
    }
    eg.flush(); // nothing to submit: must not touch a ring that is not there

    receiver.join();
    EXPECT_EQ(seen.size(), kN);
    EXPECT_TRUE(eg.drain(now_ns() + 1'000'000'000ULL));

    const auto& st = eg.stats();
    EXPECT_EQ(st.sends, kN);
    EXPECT_EQ(st.completed, kN);
    EXPECT_EQ(st.completed_bytes, bytes);
    EXPECT_EQ(st.notifs, 0u);
    EXPECT_EQ(st.waits, 0u);
    EXPECT_EQ(st.peak_inflight, 1u);
    EXPECT_EQ(st.submit_calls, 0u);
    EXPECT_TRUE(st.errnos.empty());
}

// most recent first reuses the slot just released; round robin goes through every slot before any repeats
TEST(ZcEgress, SlotOrderDecidesWhichFreeSlotIsNext) {
    constexpr unsigned kSlots = 4, kN = 20;
    for (const SlotOrder order : { SlotOrder::most_recent, SlotOrder::round_robin }) {
        auto pair = make_pair();
        ZcEgress eg(pair.a, kSlot, kSlots, EgressOp::sendmsg, order);
        eg.collect_reuse_intervals();
        std::vector<const uint8_t*> slots;
        for (unsigned k = 0; k < kN; ++k) {
            uint8_t* p = eg.reserve();
            slots.push_back(p);
            fill(p, k, 64);
            ASSERT_TRUE(eg.commit(64));
        }
        const unsigned period = order == SlotOrder::most_recent ? 1 : kSlots;
        EXPECT_EQ(std::set<const uint8_t*>(slots.begin(), slots.end()).size(), period);
        for (unsigned k = period; k < kN; ++k) { EXPECT_EQ(slots[k], slots[k - period]) << "send " << k; }
        // every use but each slot's first came exactly one period after that slot's previous use
        const auto& reuse = eg.reuse_intervals();
        EXPECT_EQ(reuse[period], kN - period);
        uint64_t all = 0;
        for (const uint64_t count : reuse) { all += count; }
        EXPECT_EQ(all, kN - period);
    }
}

// on the ring a slot stays busy until its completion is reaped, so a burst takes several slots
TEST(ZcEgress, PeakInflightCountsSlotsBusyAtOnce) {
    auto pair = make_pair();
    constexpr unsigned kSlots = 8, kBurst = 5;
    ZcEgress eg(pair.a, kSlot, kSlots, EgressOp::uring_copy);
    for (unsigned k = 0; k < kBurst; ++k) {
        fill(eg.reserve(), k, 64);
        ASSERT_TRUE(eg.commit(64));
    }
    EXPECT_EQ(eg.stats().peak_inflight, kBurst);
    EXPECT_TRUE(eg.drain(now_ns() + 2'000'000'000ULL));
    EXPECT_EQ(eg.stats().submit_calls, 1u); // the five sends left in one io_uring_enter
    EXPECT_EQ(eg.stats().completed, kBurst);
}
