//
// Created by benny on 9/4/26.
//

#include "quic_egress.hpp"
#include <sys/socket.h>
#include <sys/uio.h>
#include <algorithm>
#include <cerrno>
#include <cstring>
#include <ctime>
#include <stdexcept>
#include <string>
#include <utility>

namespace {

uint64_t now_ns() {
    timespec ts{};
    ::clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<uint64_t>(ts.tv_sec) * 1'000'000'000ULL
        + static_cast<uint64_t>(ts.tv_nsec);
}

}

ZcEgress::ZcEgress(int fd, size_t slot_size, unsigned slots, EgressOp op, SlotOrder order)
    : fd_(fd), slot_size_(slot_size), slots_(slots), op_(op), order_(order),
      slab_(static_cast<uint64_t>(slots) * slot_size), free_(slots), last_use_(slots, 0), inflight_(slots) {
    if (slots == 0 || slot_size == 0) { throw std::invalid_argument("ZcEgress: empty pool"); }

    // either order hands out slot 0 first, then 1, 2, ... while none has come back
    for (unsigned k = 0; k < slots; ++k) {
        free_[k] = order_ == SlotOrder::round_robin ? k : slots - 1 - k;
    }
    free_count_ = slots;
    if (op_ == EgressOp::sendmsg) { return; } // no ring: each send is a system call of its own

    // one CQE per send plus ont NOTIF: size the ring for both
    // a rejected SQE must not strand the rest of the burst in the SQ
    const int rv = io_uring_queue_init(slots * 2, &ring_, IORING_SETUP_SUBMIT_ALL);
    if (rv < 0) {
        throw std::runtime_error(std::string("ZcEgress: io_uring_queue_init: ")
            + std::to_string(-rv));
    }
    ring_up_ = true;

    // registration pins the slab once instead of per send
    // ENOMEM under a small memlock limit means the plain SEND_ZC path which pins per req
    iovec iov{ slab_.data(), slab_.size() };
    registered_ = (io_uring_register_buffers(&ring_, &iov, 1) == 0);
}

ZcEgress::~ZcEgress() {
    if (!ring_up_) { return; }
    const bool quiet = drain(now_ns() + 1'000'000'000ULL); // NOTIFs get one sec
    inflight_.clear(); // release the owners; no slot is handed out after
    io_uring_queue_exit(&ring_);
    // closing the ring is not completion
    if (!quiet) { (void)new std::vector<uint8_t>(std::move(slab_)); }
}

void ZcEgress::release(unsigned i) {
    free_[(free_head_ + free_count_) % slots_] = i;
    ++free_count_;
}

unsigned ZcEgress::take_free() {
    --free_count_;
    if (order_ == SlotOrder::most_recent) { return free_[(free_head_ + free_count_) % slots_]; }
    const unsigned i = free_[free_head_];
    free_head_ = (free_head_ + 1) % slots_;
    return i;
}

uint8_t* ZcEgress::reserve() {
    if (reserved_ >= 0) { return slab_.data() + static_cast<size_t>(reserved_) * slot_size_; }
    while (free_count_ == 0) {
        if (err_ != 0) { return nullptr; } // ring latched an error: waiting here cannot end
        flush();
        if (free_count_ == 0) {
            ++stats_.waits;
            reap(true);
        }
    }
    reserved_ = static_cast<int>(take_free());
    return slab_.data() + static_cast<size_t>(reserved_) * slot_size_;
}

// the kernel has its copy when sendmsg returns, so the slot goes straight back to the free slots
// errors as on the ring paths: a transient one is a lost datagram, anything else is latched
bool ZcEgress::commit_sendmsg(unsigned i, uint8_t* slot, size_t n) {
    iovec iov{ slot, n };
    msghdr msg{};
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    const ssize_t sent = ::sendmsg(fd_, &msg, 0);
    release(i);
    if (sent >= 0) {
        ++stats_.completed;
        stats_.completed_bytes += static_cast<uint64_t>(sent);
        return true;
    }
    const int e = errno;
    ++stats_.errnos[e];
    if (e == ECONNREFUSED) { refused_ = true; }
    if (e == EAGAIN || e == ENOBUFS || e == ENOMEM || e == ECONNREFUSED || e == ENETUNREACH
        || e == EHOSTUNREACH || e == EMSGSIZE) { return true; }
    ++stats_.errors;
    if (err_ == 0) { err_ = e; }
    return false;
}

bool ZcEgress::commit(size_t n) {
    if (reserved_ < 0) { throw std::logic_error("ZcEgress::commit without reserve"); }
    if (n == 0 || n > slot_size_) { throw std::invalid_argument("ZcEgress::commit bad length"); }
    if (err_ != 0) { return false; }

    const unsigned i = static_cast<unsigned>(reserved_);
    uint8_t* slot = slab_.data() + static_cast<size_t>(i) * slot_size_;

    // one use of a slot is one batch; how many batches ago the slot was last used says how warm it is
    ++uses_;
    if (!reuse_hist_.empty() && last_use_[i] != 0) {
        ++reuse_hist_[std::min<uint64_t>(uses_ - last_use_[i], reuse_hist_.size() - 1)];
    }
    last_use_[i] = uses_;

    if (op_ == EgressOp::sendmsg) {
        reserved_ = -1;
        ++stats_.sends;
        stats_.peak_inflight = std::max(stats_.peak_inflight, 1u);
        return commit_sendmsg(i, slot, n);
    }

    io_uring_sqe* sqe = io_uring_get_sqe(&ring_);
    if (!sqe) {
        flush();
        sqe = io_uring_get_sqe(&ring_);
        if (!sqe) {
            reap(true);
            sqe = io_uring_get_sqe(&ring_);
        }
        if (!sqe) {
            err_ = EAGAIN;
            return false;
        }
    }

    if (op_ == EgressOp::uring_copy) {
        io_uring_prep_send(sqe, fd_, slot, n, 0); // its one CQE is final: the slot returns on it
    } else if (registered_) {
        io_uring_prep_send_zc_fixed(sqe, fd_, slot, static_cast<unsigned>(n), 0,
                                    IORING_SEND_ZC_REPORT_USAGE, 0);
        ++stats_.fixed;
    } else {
        io_uring_prep_send_zc(sqe, fd_, slot, static_cast<unsigned>(n), 0,
                              IORING_SEND_ZC_REPORT_USAGE);
    }
    io_uring_sqe_set_data64(sqe, i);

    // slot's owner: destroying the Buffer
    inflight_[i] = Buffer(slot, n, [this, i](uint8_t*) { release(i); });
    reserved_ = -1;
    ++stats_.sends;
    stats_.peak_inflight = std::max(stats_.peak_inflight, inflight());
    return true;
}

void ZcEgress::flush() {
    if (!ring_up_) { return; }
    // submit by ring state: failed or partial submit leaves SQEs, the next flush must pick up
    while (io_uring_sq_ready(&ring_) > 0) {
        const int rv = io_uring_submit(&ring_);
        if (rv > 0) { ++stats_.submit_calls; continue; }
        if (rv < 0 && rv != -EINTR && rv != -EAGAIN && err_ == 0) { err_ = -rv; }
        break; // transient: retried on the next flush
    }
    reap(false);
}

void ZcEgress::reap(bool wait) {
    if (!ring_up_) { return; }
    io_uring_cqe* cqe = nullptr;
    if (wait) {
        if (io_uring_sq_ready(&ring_) > 0) { flush(); }
        if (io_uring_wait_cqe(&ring_, &cqe) < 0) { return; }
    } else if (io_uring_peek_cqe(&ring_, &cqe) < 0) {
        return;
    }

    while (cqe) {
        const unsigned i = static_cast<unsigned>(io_uring_cqe_get_data64(cqe));
        const int res = cqe->res;
        const unsigned flags = cqe->flags;
        io_uring_cqe_seen(&ring_, cqe);

        if (flags & IORING_CQE_F_NOTIF) {
            ++stats_.notifs;
            if (res & IORING_NOTIF_USAGE_ZC_COPIED) { ++stats_.copied; }
            inflight_[i] = Buffer{}; // erased release -> free_.push_back(i)
        } else {
            if (res >= 0) { ++stats_.completed; stats_.completed_bytes += static_cast<uint64_t>(res); }
            else { ++stats_.errnos[-res]; }
            if (flags & IORING_CQE_F_MORE) { ++stats_.more; }
            const bool refused = res == -ENOMEM || res == -ENOBUFS || res == -EAGAIN
                              || res == -EINVAL || res == -EOPNOTSUPP;
            if (res == -EINVAL || res == -EOPNOTSUPP) { unsupported_ = true; } // no SEND_ZC kernel
            if (refused) {
                // this datagram was never sent; QUIC does a copy when loss
                ++stats_.fallback;
                if (::send(fd_, inflight_[i].ptr, inflight_[i].size, 0) < 0
                    && errno != EAGAIN && errno != ENOBUFS && errno != ENOMEM
                    && errno != ECONNREFUSED && errno != ENETUNREACH && errno != EHOSTUNREACH
                    && errno != EMSGSIZE) { // transient = loss
                    ++stats_.errors;
                    if (err_ == 0) { err_ = errno; }
                }
            } else if (res == -ECONNREFUSED || res == -ENETUNREACH || res == -EHOSTUNREACH
                       || res == -EMSGSIZE) {
                // ICMP report about an earlier datagram, or longer than the link MTU: lost, QUIC resends
                if (res == -ECONNREFUSED) { refused_ = true; }
            } else if (res < 0) {
                ++stats_.errors;
                if (err_ == 0) { err_ = -res; }
            }

            if (!(flags & IORING_CQE_F_MORE)) { // no NOTIF will follow, final for this slot
                inflight_[i] = Buffer{};
            }
        }
        if (io_uring_peek_cqe(&ring_, &cqe) < 0) { cqe = nullptr; }
    }
}

bool ZcEgress::drain(uint64_t dealine_ns) {
    if (!ring_up_) { return inflight() == 0; }
    flush();
    while (inflight() > 0 && now_ns() < dealine_ns) {
        __kernel_timespec ts{ 0, 50'000'000 }; // 50 ms slices to satisfy the deadline
        io_uring_cqe *cqe = nullptr;
        (void)io_uring_wait_cqe_timeout(&ring_, &cqe, &ts);
        flush(); // resubmit then reap
    }
    return inflight() == 0;
}
