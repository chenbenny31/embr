//
// Created by benny on 6/6/26.
//

#include "test_hash_parallel.h"
#include <algorithm>
#include <sched.h>

TEST(ParallelHash, WorkersFollowBatchesAndAffinity) {
    const auto budget = hash_cpu_budget();
    const auto lanes = sha256_lanes();
    EXPECT_EQ(hash_workers(0), 0u);
    EXPECT_EQ(hash_workers(lanes), 1u);
    EXPECT_EQ(hash_workers(lanes + 1), std::min(2u, budget));
    EXPECT_EQ(hash_workers(lanes * budget), budget);

    cpu_set_t before{}, one{};
    ASSERT_EQ(::sched_getaffinity(0, sizeof(before), &before), 0);
    for (int i = 0; i < CPU_SETSIZE; ++i) {
        if (CPU_ISSET(i, &before)) {
            CPU_SET(i, &one);
            break;
        }
    }
    ASSERT_EQ(::sched_setaffinity(0, sizeof(one), &one), 0);
    EXPECT_EQ(hash_workers(lanes * budget), 1u);
    ASSERT_EQ(::sched_setaffinity(0, sizeof(before), &before), 0);
    EXPECT_EQ(hash_workers(lanes * budget), budget);
}
