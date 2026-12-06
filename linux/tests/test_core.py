"""Unit tests for the parsing and scoring logic (no NetworkManager or display needed)."""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
import wifi_ap_picker as w  # noqa: E402

NMCLI = (
    "*:CampusNet:AA\\:BB\\:CC\\:00\\:00\\:01:36:5180 MHz:82:wlan0\n"
    " :CampusNet:AA\\:BB\\:CC\\:00\\:00\\:02:6:2437 MHz:88:wlan0\n"
    " :CampusNet:AA\\:BB\\:CC\\:00\\:00\\:03:6:2437 MHz:83:wlan0\n"
    " :Cafe\\:Guest:AA\\:BB\\:CC\\:00\\:00\\:04:8:2447 MHz:70:wlan0\n"
    " ::AA\\:BB\\:CC\\:00\\:00\\:05:149:5745 MHz:30:wlan0\n"
)

IW = """BSS aa:bb:cc:00:00:01(on wlan0) -- associated
\tfreq: 5180
\tsignal: -63.00 dBm
\tSSID: CampusNet
BSS aa:bb:cc:00:00:04(on wlan0)
\tfreq: 2447
\tsignal: -59.00 dBm
\tSSID: Cafe:Guest
\tBSS Load:
\t\t * station count: 4
\t\t * channel utilisation: 207/255
\t\t * available admission capacity: 0 [*32us]
"""


class ParseTests(unittest.TestCase):
    def test_split_terse_unescapes_colons(self):
        self.assertEqual(w.split_terse("a\\:b:c\\\\d:"), ["a:b", "c\\d", ""])

    def test_nmcli_list(self):
        aps = w.parse_nmcli_wifi_list(NMCLI)
        self.assertEqual(len(aps), 5)
        a = aps[0]
        self.assertTrue(a.in_use)
        self.assertEqual((a.ssid, a.bssid, a.channel, a.band, a.freq, a.signal_pct, a.device),
                         ("CampusNet", "aa:bb:cc:00:00:01", 36, "5 GHz", 5180, 82, "wlan0"))
        self.assertEqual(a.rssi, -59)               # 82 / 2 - 100
        self.assertEqual(aps[3].ssid, "Cafe:Guest")  # escaped colon inside SSID
        self.assertFalse(aps[1].in_use)
        self.assertEqual(aps[4].ssid, "")            # hidden network

    def test_iw_dump(self):
        d = w.parse_iw_scan_dump(IW)
        self.assertEqual(d["aa:bb:cc:00:00:01"], {"rssi": -63})
        self.assertEqual(d["aa:bb:cc:00:00:04"], {"rssi": -59, "stations": 4, "util_pct": 81})

    def test_freq_to_channel(self):
        self.assertEqual(w.freq_to_band_channel(2412), ("2.4 GHz", 1))
        self.assertEqual(w.freq_to_band_channel(2484), ("2.4 GHz", 14))
        self.assertEqual(w.freq_to_band_channel(5180), ("5 GHz", 36))
        self.assertEqual(w.freq_to_band_channel(5955), ("6 GHz", 1))


class ScoreTests(unittest.TestCase):
    def test_matches_windows_scoring(self):
        # Same inputs as the Windows build gave: 5 GHz, -63 dBm, alone on its channel -> 77
        ap = w.AP(ssid="X", bssid="1", rssi=-63, band="5 GHz", channel=36)
        w.analyze([ap])
        self.assertEqual(ap.score, 77)
        self.assertEqual(ap.load_pct, 0)
        self.assertAlmostEqual(ap.dist_m, 3.7, places=1)

    def test_measured_load_and_overlap(self):
        aps = w.parse_nmcli_wifi_list(NMCLI)
        extra = w.parse_iw_scan_dump(IW)
        for a in aps:
            e = extra.get(a.bssid, {})
            a.rssi = e.get("rssi", a.rssi); a.stations = e.get("stations", -1); a.util_pct = e.get("util_pct", -1)
        w.analyze(aps)
        by = {a.bssid[-1]: a for a in aps}
        self.assertTrue(by["4"].load_measured)
        self.assertEqual(by["4"].load_pct, 81)
        self.assertEqual(by["2"].aps_near_channel, 3)   # ch 6, 6 and 8 overlap on 2.4 GHz
        self.assertFalse(by["2"].load_measured)

    def test_auto_lock_prefers_current_unless_clearly_better(self):
        a = w.AP(ssid="N", bssid="a", score=80)
        b = w.AP(ssid="N", bssid="b", score=83)
        c = w.AP(ssid="N", bssid="c", score=90)
        self.assertEqual(w.pick_auto_lock_target([a, b], "N", "a").bssid, "a")   # +3: stay
        self.assertEqual(w.pick_auto_lock_target([a, c], "N", "a").bssid, "c")   # +10: move
        self.assertEqual(w.pick_auto_lock_target([a, c], "N", None).bssid, "c")
        self.assertIsNone(w.pick_auto_lock_target([a], "Other", "a"))

    def test_relock_only_when_faded_and_much_worse(self):
        locked = w.AP(ssid="N", bssid="a", rssi=-80, score=30)
        good = w.AP(ssid="N", bssid="b", rssi=-50, score=80)
        self.assertEqual(w.should_relock([locked, good], locked).bssid, "b")
        strong = w.AP(ssid="N", bssid="a", rssi=-60, score=70)
        self.assertIsNone(w.should_relock([strong, good], strong))              # not faded
        self.assertEqual(w.should_relock([good], locked).bssid, "b")            # locked AP gone


if __name__ == "__main__":
    unittest.main()
