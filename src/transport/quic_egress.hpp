//
// Created by benny on 9/4/26.
//

// io_uring SEND_ZC egress for one connected UDP socket
// one packet slot is handed to ngtcp2 as assembly dest, commit as IORING_OP_SEND_ZC
// owned by Buffer erased release returns the slot to free list
// kernel may read the slot until the IORING_CQE_F_NOTIF completion: pool lives beside unacked_
//
// Completion rule: send CQE carries IORING_CQE_F_MORE when NOTIF will follow: keep slot
// a send CQE with F_MORe is final and slot releases on it

#pragma once

#include "core/protocol.hpp"
#include <liburing.h>
#include <cstddef>
#include <cstdint>
#include <map>
#include <vector>

// how commit() hands a slot to the kernel. send_zc is what embr runs; the other two are baselines for
// experiments from the same slab: a plain IORING_OP_SEND through the same ring (the kernel copies, no
// NOTIF follows), and sendmsg (no ring; the slot is free again when the call returns)
enum class EgressOp { send_zc, uring_copy, sendmsg };
// which free slot reserve() takes: the one released last, or the one that has been free the longest
enum class SlotOrder { most_recent, round_robin };

class ZcEgress {
public:
    // fd must be a connected UDP sockets; throw if the ring cannot be created
    ZcEgress(int fd, size_t slot_size, unsigned slots,
             EgressOp op = EgressOp::send_zc, SlotOrder order = SlotOrder::most_recent);
    ~ZcEgress(); // drains outstanding sends (bounded), then exits the ring

    ZcEgress(const ZcEgress&) = delete;
    ZcEgress& operator=(const ZcEgress&) = delete;

    // assembly dest for the next datagram; the same slot is returned again until commit() takes it
    // nullptr once the ring has latched an error: the caller should stop using the egress
    uint8_t* reserve();
    // enqueue the reserved slot as one SEND_ZC of n bytes; false on a latched error
    bool commit(size_t n);
    // submit queued SQEs and recycle any completed slots without blocking
    void flush();
    // wait until every committed slot been released or pass the DDL, return true
    bool drain(uint64_t dealine_ns);

    size_t slot_size() const { return slot_size_; }
    unsigned slots() const { return slots_; }
    unsigned inflight() const { return slots_ - free_count_ - (reserved_ >= 0 ? 1u : 0u); }
    bool registered() { return registered_; }
    EgressOp op() const { return op_; }
    SlotOrder order() const { return order_; }
    unsigned queue_depth() const { return ring_up_ ? ring_.sq.ring_entries : 0; } // 0: no ring (sendmsg)
    // reuse intervals are counted from here on: [k] = slot uses that came k batches after the slot's
    // previous use, the last bucket taking everything longer
    void collect_reuse_intervals() { reuse_hist_.assign(1025, 0); }
    const std::vector<uint64_t>& reuse_intervals() const { return reuse_hist_; }
    bool unsupported() const { return unsupported_; } // kernel reject SEND_ZC
    bool refused() const { return refused_; } // a send completed with ECONNREFUSED at some point
    int error() const { return err_; } // first negative send result as errno; 0 if none

    struct Stats {
        uint64_t sends{0};
        uint64_t notifs{0};
        uint64_t copied{0};
        uint64_t fallback{0}; // copies attempted after a refused SEND_ZC; failed copy also counts
        uint64_t waits{0}; // reserve() found every slot in flight and blocked for a completion
        uint64_t errors{0};
        uint64_t completed{0};       // sends the kernel accepted
        uint64_t completed_bytes{0}; // and their bytes
        uint64_t fixed{0};           // sends prepared against the registered slab
        uint64_t more{0};            // send completions that promised a NOTIF; equals notifs once drained
        uint64_t submit_calls{0};    // io_uring_enter calls that took at least one send
        unsigned peak_inflight{0};   // most slots busy at once
        std::map<int, uint64_t> errnos; // failed sends by errno, whatever was done about them
    };
    const Stats& stats() const { return stats_;}

private:
    void reap(bool wait); // process CQEs; blocks for least one if wait
    void release(unsigned i);
    unsigned take_free();   // by order_; the caller has checked free_count_
    bool commit_sendmsg(unsigned i, uint8_t* slot, size_t n);

    int fd_;
    size_t slot_size_;
    unsigned slots_;
    io_uring ring_{};
    bool ring_up_{false};
    bool registered_{false};
    EgressOp op_;
    SlotOrder order_;
    bool unsupported_{false};
    bool refused_{false};

    // destruction order: inflight_ hold Buffers (their release touches free_)
    std::vector<uint8_t> slab_;
    std::vector<unsigned> free_; // a ring of slot numbers: released at the tail, taken at the tail or the head
    unsigned free_head_{0};
    unsigned free_count_{0};
    std::vector<uint64_t> last_use_; // per slot: the batch number of its last use, 0 = never
    uint64_t uses_{0};
    std::vector<uint64_t> reuse_hist_; // empty unless collect_reuse_intervals()
    std::vector<Buffer> inflight_; // declared last -> destroy first

    int reserved_{-1};
    int err_{0};
    Stats stats_;
};
