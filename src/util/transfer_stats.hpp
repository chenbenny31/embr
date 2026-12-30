#pragma once

#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <string_view>

inline bool transfer_stats_enabled() {
    const char* value = std::getenv("EMBR_STATS");
    return value && std::string_view(value) == "1";
}

// one line per phase, including a failed attempt. Process CPU includes the hash workers.
class TransferStats {
public:
    explicit TransferStats(const char* phase) : phase_(phase) {
        if (!enabled_) { return; }
        start_ = micros(CLOCK_MONOTONIC);
        cpu_ = micros(CLOCK_PROCESS_CPUTIME_ID);
    }

    // boundaries of the first and last file I/O calls, measured from entry to this phase
    void begin_chunk() {
        if (enabled_ && begin_ < 0) { begin_ = micros(CLOCK_MONOTONIC) - start_; }
    }
    void end_chunk(uint64_t bytes) {
        if (!enabled_) { return; }
        end_ = micros(CLOCK_MONOTONIC) - start_;
        bytes_ += bytes;
    }
    // count only the calling thread, since receiving and hashing can overlap
    template<class F>
    void time_rx_hash(F hash) {
        if (!enabled_) { hash(); return; }
        const auto start = micros(CLOCK_THREAD_CPUTIME_ID);
        hash();
        const auto elapsed = micros(CLOCK_THREAD_CPUTIME_ID) - start;
        rx_hash_cpu_us_.fetch_add(elapsed, std::memory_order_relaxed);
    }

    void finish(const char* status) { status_ = status; }
    void prepared(const char* status, uint64_t file_size) {
        bytes_ = file_size;
        finish(status);
    }

    ~TransferStats() {
        if (!enabled_) { return; }
        const auto wall = micros(CLOCK_MONOTONIC) - start_;
        const auto cpu = micros(CLOCK_PROCESS_CPUTIME_ID) - cpu_;
        std::fprintf(stderr, "[transfer] phase=%s status=%s bytes=%llu data_begin_us=%lld"
                     " data_end_us=%lld wall_us=%lld cpu_us=%lld",
                     phase_, status_, static_cast<unsigned long long>(bytes_), begin_, end_, wall, cpu);
        if (bytes_ && (std::string_view(status_) == "verified" || std::string_view(status_) == "sent")) {
            std::fprintf(stderr, " cpu_s_per_gib=%.6f", cpu / 1e6 * (1ULL << 30) / bytes_);
        }
        if (bytes_ && std::string_view(status_) == "verified") {
            const auto hash = rx_hash_cpu_us_.load(std::memory_order_relaxed);
            if (hash >= 0 && hash <= cpu) {
                std::fprintf(stderr, " rx_hash_cpu_us=%lld cpu_excl_rx_hash_us=%lld", hash, cpu - hash);
            }
        }
        std::fputc('\n', stderr);
    }

private:
    static long long micros(clockid_t clock) {
        timespec ts{};
        ::clock_gettime(clock, &ts);
        return ts.tv_sec * 1'000'000LL + ts.tv_nsec / 1000;
    }

    const bool enabled_{transfer_stats_enabled()};
    const char* phase_;
    const char* status_{"failed"};
    long long start_{0}, cpu_{0}, begin_{-1}, end_{-1};
    uint64_t bytes_{0};
    std::atomic<long long> rx_hash_cpu_us_{0};
};
