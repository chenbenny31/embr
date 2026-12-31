"""Offline checks for the paired TCP benchmark."""

import unittest

from tcp_nginx_wan import check_policy, schedule


class TcpTrials(unittest.TestCase):
    def test_original_order(self):
        self.assertEqual(schedule([0, 1], None), {
            0: ("nginx", "tcp", "iperf3"), 1: ("iperf3", "tcp", "nginx")})

    def test_seed_balances_measured_pairs_separately(self):
        blocks = range(-1, 11)
        for seed in (0, 1, 413):
            plan = schedule(blocks, seed)
            self.assertEqual(plan, schedule(blocks, seed))
            self.assertEqual(list(plan), list(blocks))
            for pair in plan.values():
                self.assertCountEqual(pair, ["tcp-linux", "tcp-grow"])
            for group in (range(-1, 1), range(1, 11)):
                self.assertEqual(sum(plan[b][0] == "tcp-grow" for b in group), len(group) // 2)

    def test_growth_can_stay_at_the_linux_limit(self):
        enabled = "[tcp] phase=accept sndbuf_policy=grow\n"
        step = "[tcp] phase=send_buffer bytes=33554432 sndbuf=4194304 new_sndbuf=8388608\n"
        self.assertEqual(check_policy(enabled, "grow"), [])
        self.assertEqual(check_policy(enabled + step, "grow"),
                         [dict(bytes=33554432, sndbuf=4194304, new_sndbuf=8388608)])

    def test_reject_unconfirmed_or_contaminated_control(self):
        linux = "[tcp] phase=accept sndbuf_policy=linux\n"
        for log in ("", linux * 2, linux.replace("linux", "grow"),
                    linux + "[tcp] phase=send_buffer bytes=33554432\n"):
            with self.assertRaises(RuntimeError):
                check_policy(log, "linux")


if __name__ == "__main__":
    unittest.main()
