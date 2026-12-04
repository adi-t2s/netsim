#!/usr/bin/env python3
"""Acceptance tests for the delay shape (delay_dist) and bit error rate (ber) condition fields.

Run with the rig up, under the rig lock:
  rig/lock.sh bash -c 'rig/rig.sh up && python3 rig/test_link_options.py -v; rc=$?; rig/rig.sh down; exit $rc'
"""
import statistics
import unittest

from test_acceptance import Base, X, api, binom_tol, kernel_state, ping


def spread(rtts):
    return statistics.pstdev(rtts)


class T10LinkOptions(Base):
    def test_delay_dist_validation(self):
        code, data = api("POST", "/conditions", {"latency_ms": 100, "jitter_ms": 10, "delay_dist": "gaussian",
                                                 "duration_s": 30})
        self.assertEqual(code, 400, data)
        self.assertEqual(data["error"]["field"], "delay_dist")

    def test_ber_clamped(self):
        data = self.apply("/conditions", {"ber": 0.5, "duration_s": 30})
        self.assertIn("ber", data.get("clamped", []), data)

    def test_uniform_is_bounded(self):
        # Uniform jitter: each direction's delay stays within 100 ms +- 30 ms, so the RTT stays within 200 +- 60.
        self.apply("/conditions", {"latency_ms": 200, "jitter_ms": 30, "duration_s": 60})
        rtts, _ = ping("client-a", X, 300, 0.02)
        self.assertGreater(len(rtts), 250)
        self.assertGreaterEqual(min(rtts), 200 - 60 - 2, rtts[:20])
        self.assertLessEqual(max(rtts), 200 + 60 + 10, sorted(rtts)[-10:])
        # Sum of two uniforms of half-width 30: sd = 30 * sqrt(2/3) = 24.5 ms.
        self.assertTrue(18 < spread(rtts) < 31, spread(rtts))

    def test_normal_has_tails(self):
        # Normal jitter with sd 30 per direction: RTT sd = 30 * sqrt(2) = 42 ms, and about 15% of RTTs fall
        # outside 200 +- 60 ms, which uniform jitter never produces. Applying it also proves tc found the table.
        self.apply("/conditions", {"latency_ms": 200, "jitter_ms": 30, "delay_dist": "normal", "duration_s": 60})
        self.assertIn("netem", kernel_state())
        rtts, _ = ping("client-a", X, 300, 0.02)
        self.assertGreater(len(rtts), 250)
        self.assertTrue(34 < spread(rtts) < 52, spread(rtts))
        outside = sum(1 for r in rtts if r < 140 or r > 262) / len(rtts)
        self.assertGreater(outside, 0.05, outside)

    def test_pareto_applies(self):
        self.apply("/conditions", {"latency_ms": 100, "jitter_ms": 20, "delay_dist": "pareto", "duration_s": 30})
        rtts, loss = ping("client-a", X, 50, 0.02)
        self.assertLess(loss, 0.1)
        self.assertGreater(statistics.mean(rtts), 60)

    def test_tiny_rates_reach_netem(self):
        # 0.0002 % round trip and ber 1e-12 are far below 0.001 %; they must still be set, not rounded to 0.
        self.apply("/conditions", {"loss_pct": 0.0002, "ber": 1e-12, "duration_s": 30})
        s = kernel_state()
        self.assertIn("loss", s, s)
        self.assertIn("corrupt", s, s)

    def test_ber_loses_full_size_packets(self):
        # ber 1e-5 -> 1 - (1 - 1e-5)^12000 = 11.3% of 1500-byte packets corrupted in each direction. The
        # receiver drops them on checksum, so a full-size ping loses 1 - (1 - 0.113)^2 = 21.3% round trip.
        self.apply("/conditions", {"ber": 0.00001, "duration_s": 60})
        _, loss = ping("client-a", f"-s 1472 {X}", 400, 0.01)
        expected = 1 - (1 - (1 - (1 - 1e-5) ** 12000)) ** 2
        self.assertAlmostEqual(loss, expected, delta=binom_tol(expected, 400, 0.3))


if __name__ == "__main__":
    unittest.main()
