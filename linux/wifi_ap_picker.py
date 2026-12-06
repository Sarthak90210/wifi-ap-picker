#!/usr/bin/env python3
"""WiFi AP Picker for Linux (NetworkManager).

Lists every access point (BSSID) that shares a network name, scores them by signal and load,
connects to the one you pick and keeps you on it. Uses `nmcli`; also reads `iw` scan results
when available for exact signal and the BSS Load element (client count, channel utilization).

    wifi_ap_picker.py               open the window
    wifi_ap_picker.py --background  start hidden (used for start-at-login); keeps the lock running
    wifi_ap_picker.py --install     add a launcher to your applications menu
"""
import json
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from typing import List, Optional

APP_NAME = "WiFi AP Picker"
APP_ID = "wifi-ap-picker"
CONFIG_DIR = os.path.join(os.environ.get("XDG_CONFIG_HOME", os.path.expanduser("~/.config")), APP_ID)
STATE_DIR = os.path.join(os.environ.get("XDG_STATE_HOME", os.path.expanduser("~/.local/state")), APP_ID)
AUTOSTART_FILE = os.path.join(os.environ.get("XDG_CONFIG_HOME", os.path.expanduser("~/.config")), "autostart", APP_ID + ".desktop")
LOG_FILE = os.path.join(STATE_DIR, "log.txt")
PID_FILE = os.path.join(STATE_DIR, "instance.lock")


# ---------------------------------------------------------------- model + scoring (no GUI, unit-tested)

@dataclass
class AP:
    ssid: str = ""
    bssid: str = ""
    rssi: int = -100
    freq: int = 0
    channel: int = 0
    band: str = "?"
    signal_pct: int = 0
    in_use: bool = False
    device: str = ""
    stations: int = -1      # BSS Load element; -1 = AP doesn't advertise it
    util_pct: int = -1      # channel utilization %, -1 = unknown
    aps_near_channel: int = 0
    load_pct: int = 0
    load_measured: bool = False
    dist_m: float = 0.0
    score: float = 0.0


def freq_to_band_channel(f: int):
    if 2412 <= f <= 2484:
        return "2.4 GHz", 14 if f == 2484 else (f - 2407) // 5
    if 5150 <= f < 5925:
        return "5 GHz", (f - 5000) // 5
    if f >= 5925:
        return "6 GHz", (f - 5950) // 5
    return "?", 0


def split_terse(line: str) -> List[str]:
    """Split one line of `nmcli -t -e yes` output on unescaped ':'."""
    out, cur, i = [], [], 0
    while i < len(line):
        c = line[i]
        if c == "\\" and i + 1 < len(line):
            cur.append(line[i + 1]); i += 2; continue
        if c == ":":
            out.append("".join(cur)); cur = []
        else:
            cur.append(c)
        i += 1
    out.append("".join(cur))
    return out


NMCLI_FIELDS = "IN-USE,SSID,BSSID,CHAN,FREQ,SIGNAL,DEVICE"


def parse_nmcli_wifi_list(text: str) -> List[AP]:
    aps = []
    for line in text.splitlines():
        if not line.strip():
            continue
        parts = split_terse(line)
        if len(parts) < 7:
            continue
        in_use, ssid, bssid, chan, freq, sig, dev = parts[:7]
        ap = AP(ssid=ssid, bssid=bssid.lower(), in_use=in_use.strip() == "*", device=dev)
        m = re.match(r"(\d+)", freq.strip())
        ap.freq = int(m.group(1)) if m else 0
        ap.band, ap.channel = freq_to_band_channel(ap.freq)
        if chan.strip().isdigit():
            ap.channel = int(chan)
        ap.signal_pct = int(sig) if sig.strip().isdigit() else 0
        ap.rssi = round(ap.signal_pct / 2 - 100)   # NetworkManager maps dBm -> % as 2*(dBm+100)
        aps.append(ap)
    return aps


def parse_iw_scan_dump(text: str) -> dict:
    """bssid -> {'rssi': int, 'stations': int, 'util_pct': int} from `iw dev X scan dump`."""
    res, cur = {}, None
    for raw in text.splitlines():
        line = raw.strip()
        m = re.match(r"BSS ([0-9a-fA-F:]{17})", line)
        if m:
            cur = {}
            res[m.group(1).lower()] = cur
            continue
        if cur is None:
            continue
        m = re.match(r"signal:\s*(-?\d+(?:\.\d+)?) dBm", line)
        if m:
            cur["rssi"] = round(float(m.group(1)))
        m = re.search(r"station count:\s*(\d+)", line)
        if m:
            cur["stations"] = int(m.group(1))
        m = re.search(r"channel utili[sz]ation:\s*(\d+)/255", line)
        if m:
            cur["util_pct"] = round(int(m.group(1)) * 100 / 255)
    return res


def analyze(aps: List[AP]) -> None:
    for b in aps:
        b.aps_near_channel = sum(
            1 for o in aps
            if o.band == b.band and (abs(o.channel - b.channel) <= 4 if b.band == "2.4 GHz" else o.channel == b.channel))
        if b.util_pct >= 0:
            b.load_pct, b.load_measured = b.util_pct, True
        else:
            est = (b.aps_near_channel - 1) * 12 + (20 if b.band == "2.4 GHz" else 0)
            b.load_pct, b.load_measured = max(0, min(100, est)), False
        if b.stations >= 0:
            b.load_pct = max(b.load_pct, min(100, b.stations * 2))
        ref = -40 if b.band == "2.4 GHz" else (-46 if b.band == "5 GHz" else -48)   # RSSI at 1 m
        b.dist_m = 10 ** ((ref - b.rssi) / 30.0)                                     # indoor path-loss exponent 3
        signal_score = max(0.0, min(100.0, (b.rssi + 90) * 2.0))                     # -90 dBm=0, -40 dBm=100
        b.score = round(0.6 * signal_score + 0.4 * (100 - b.load_pct) + (0 if b.band == "2.4 GHz" else 5))


def pick_auto_lock_target(aps: List[AP], ssid: str, current_bssid: Optional[str]) -> Optional[AP]:
    """Best AP for ssid, but stay on the current one unless the best is 5+ points better."""
    cands = [a for a in aps if a.ssid == ssid]
    if not cands:
        return None
    best = max(cands, key=lambda a: a.score)
    mine = next((a for a in cands if a.bssid == current_bssid), None)
    return mine if mine is not None and best.score - mine.score < 5 else best


def should_relock(aps: List[AP], locked: AP) -> Optional[AP]:
    """If the locked AP faded (moved away) and another is 15+ points better, return the new target."""
    cands = [a for a in aps if a.ssid == locked.ssid]
    if not cands:
        return None
    best = max(cands, key=lambda a: a.score)
    now = next((a for a in cands if a.bssid == locked.bssid), None)
    faded = now is None or now.rssi < -75
    if faded and best.bssid != locked.bssid and best.score - (now.score if now else 0) >= 15:
        return best
    return None


# ---------------------------------------------------------------- system access

def log(msg: str) -> None:
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        if os.path.exists(LOG_FILE) and os.path.getsize(LOG_FILE) > 200 * 1024:
            with open(LOG_FILE) as f:
                lines = f.readlines()
            with open(LOG_FILE, "w") as f:
                f.writelines(lines[len(lines) // 2:])
        with open(LOG_FILE, "a") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S") + "  " + msg + "\n")
    except OSError:
        pass


def run(cmd: List[str], timeout: float = 30) -> subprocess.CompletedProcess:
    env = dict(os.environ, LC_ALL="C")
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)


class NetworkManager:
    def available(self) -> Optional[str]:
        if not shutil.which("nmcli"):
            return "nmcli not found. This app needs NetworkManager."
        r = run(["nmcli", "-t", "-f", "RUNNING", "general"])
        if r.returncode != 0 or "running" not in r.stdout:
            return "NetworkManager is not running."
        return None

    def rescan(self) -> None:
        run(["nmcli", "device", "wifi", "rescan"])   # may be refused while busy; cached list still works

    def scan(self) -> List[AP]:
        r = run(["nmcli", "-t", "-e", "yes", "-f", NMCLI_FIELDS, "device", "wifi", "list", "--rescan", "no"])
        if r.returncode != 0:
            raise RuntimeError(r.stderr.strip() or "nmcli failed")
        aps = parse_nmcli_wifi_list(r.stdout)
        if shutil.which("iw"):
            for dev in {a.device for a in aps if a.device}:
                d = run(["iw", "dev", dev, "scan", "dump"])
                if d.returncode == 0:
                    extra = parse_iw_scan_dump(d.stdout)
                    for a in aps:
                        e = extra.get(a.bssid)
                        if e:
                            a.rssi = e.get("rssi", a.rssi)
                            a.stations = e.get("stations", -1)
                            a.util_pct = e.get("util_pct", -1)
        analyze(aps)
        return aps

    def connection_for_ssid(self, ssid: str, device: str) -> Optional[str]:
        r = run(["nmcli", "-t", "-e", "yes", "-f", "NAME,TYPE,DEVICE", "connection", "show", "--active"])
        for line in r.stdout.splitlines():
            name, typ, dev = (split_terse(line) + ["", "", ""])[:3]
            if typ == "802-11-wireless" and (not device or dev == device):
                s = run(["nmcli", "-g", "802-11-wireless.ssid", "connection", "show", "id", name]).stdout.strip()
                if s == ssid:
                    return name
        r = run(["nmcli", "-t", "-e", "yes", "-f", "NAME,TYPE", "connection", "show"])
        for line in r.stdout.splitlines():
            name, typ = (split_terse(line) + ["", ""])[:2]
            if typ == "802-11-wireless":
                s = run(["nmcli", "-g", "802-11-wireless.ssid", "connection", "show", "id", name]).stdout.strip()
                if s == ssid:
                    return name
        return None

    def connect(self, ap: AP) -> None:
        name = self.connection_for_ssid(ap.ssid, ap.device)
        if name is None:
            raise RuntimeError("No saved connection for '%s'. Connect to it once from your normal Wi-Fi menu, then try again." % ap.ssid)
        cmd = ["nmcli", "connection", "up", "id", name, "ap", ap.bssid.upper()]
        if ap.device:
            cmd += ["ifname", ap.device]
        r = run(cmd, timeout=60)
        if r.returncode != 0:
            raise RuntimeError(r.stderr.strip() or r.stdout.strip() or "nmcli connection up failed")


def load_settings() -> dict:
    try:
        with open(os.path.join(CONFIG_DIR, "settings.json")) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_settings(s: dict) -> None:
    try:
        os.makedirs(CONFIG_DIR, exist_ok=True)
        with open(os.path.join(CONFIG_DIR, "settings.json"), "w") as f:
            json.dump(s, f)
    except OSError:
        pass


def launch_command() -> str:
    if getattr(sys, "frozen", False):
        return '"%s"' % sys.executable
    return '"%s" "%s"' % (sys.executable, os.path.abspath(__file__))


def resource(name: str) -> Optional[str]:
    for base in (getattr(sys, "_MEIPASS", ""), os.path.dirname(os.path.abspath(__file__)),
                 os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "icons")):
        p = os.path.join(base, name)
        if base and os.path.exists(p):
            return p
    return None


def desktop_entry(extra_args: str = "") -> str:
    icon = os.path.expanduser("~/.local/share/icons/hicolor/256x256/apps/%s.png" % APP_ID)
    return ("[Desktop Entry]\nType=Application\nName=%s\nComment=Pick and lock onto one Wi-Fi access point\n"
            "Exec=%s%s\nIcon=%s\nTerminal=false\nCategories=Network;Utility;\nX-GNOME-Autostart-enabled=true\n"
            % (APP_NAME, launch_command(), extra_args, icon if os.path.exists(icon) else "network-wireless"))


def set_autostart(on: bool) -> None:
    if on:
        os.makedirs(os.path.dirname(AUTOSTART_FILE), exist_ok=True)
        with open(AUTOSTART_FILE, "w") as f:
            f.write(desktop_entry(" --background"))
    elif os.path.exists(AUTOSTART_FILE):
        os.remove(AUTOSTART_FILE)


def install_launcher() -> None:
    icon_src = resource("app-256.png")
    if icon_src:
        d = os.path.expanduser("~/.local/share/icons/hicolor/256x256/apps")
        os.makedirs(d, exist_ok=True)
        shutil.copy(icon_src, os.path.join(d, APP_ID + ".png"))
    d = os.path.expanduser("~/.local/share/applications")
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, APP_ID + ".desktop"), "w") as f:
        f.write(desktop_entry())
    print("Added %s to your applications menu." % APP_NAME)


def claim_single_instance() -> bool:
    """True if we are the only instance. Otherwise asks the running one to show its window."""
    import fcntl
    os.makedirs(STATE_DIR, exist_ok=True)
    f = open(PID_FILE, "a+")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        f.seek(0)
        try:
            os.kill(int(f.read().strip()), signal.SIGUSR1)
        except (ValueError, OSError):
            pass
        return False
    f.seek(0); f.truncate(); f.write(str(os.getpid())); f.flush()
    claim_single_instance.handle = f   # keep the lock for the life of the process
    return True


# ---------------------------------------------------------------- GUI

def run_gui(background: bool) -> None:
    import tkinter as tk
    from tkinter import ttk, messagebox

    nm = NetworkManager()
    settings = load_settings()
    root = tk.Tk()
    root.title(APP_NAME)
    root.geometry("1060x560")
    root.minsize(820, 380)
    icons = {}
    for key, fname in (("idle", "app-64.png"), ("locked", "locked-64.png")):
        p = resource(fname)
        if p:
            try:
                icons[key] = tk.PhotoImage(file=p)
            except tk.TclError:
                pass
    if "idle" in icons:
        root.iconphoto(True, icons["idle"])

    state = {"all": [], "locked": None, "last_lock_attempt": 0.0, "reconnects": 0,
             "auto_pending": True, "scanning": False, "last_scan": 0.0, "show_flag": False}
    results: "queue.Queue" = queue.Queue()

    # widgets
    top = ttk.Frame(root, padding=(8, 8, 8, 0)); top.pack(fill="x")
    ttk.Label(top, text="Network (SSID):").pack(side="left")
    ssid_var = tk.StringVar()
    ssid_box = ttk.Combobox(top, textvariable=ssid_var, state="readonly", width=28); ssid_box.pack(side="left", padx=4)
    scan_btn = ttk.Button(top, text="Scan now"); scan_btn.pack(side="left", padx=4)
    current_var = tk.StringVar(); ttk.Label(top, textvariable=current_var).pack(side="left", padx=16)

    ttk.Label(root, foreground="gray", padding=(10, 4), wraplength=1000, justify="left",
              text="Green = recommended. Bold = connected now. Score = 60% signal + 40% free airtime (+5 for 5/6 GHz). "
                   "Distance is a rough guess from signal. Double-click a row to connect.").pack(fill="x")

    cols = [("mark", "", 50), ("bssid", "Access point (BSSID)", 160), ("band", "Band", 70), ("ch", "Ch", 45),
            ("signal", "Signal", 65), ("rssi", "RSSI", 75), ("dist", "Est. distance", 95), ("clients", "Clients", 65),
            ("busy", "Channel busy", 115), ("aps", "APs on ch.", 85), ("score", "Score", 60)]
    frame = ttk.Frame(root, padding=(8, 0)); frame.pack(fill="both", expand=True)
    tree = ttk.Treeview(frame, columns=[c[0] for c in cols], show="headings", selectmode="browse")
    for cid, title, w in cols:
        tree.heading(cid, text=title); tree.column(cid, width=w, anchor="w", stretch=cid == "bssid")
    sb = ttk.Scrollbar(frame, orient="vertical", command=tree.yview); tree.configure(yscrollcommand=sb.set)
    tree.pack(side="left", fill="both", expand=True); sb.pack(side="right", fill="y")
    bold = ("TkDefaultFont", 10, "bold")
    tree.tag_configure("best", background="#c8f0c8")
    tree.tag_configure("connected", font=bold)

    row1 = ttk.Frame(root, padding=(8, 6)); row1.pack(fill="x")
    connect_btn = ttk.Button(row1, text="Connect to selected"); connect_btn.pack(side="left")
    best_btn = ttk.Button(row1, text="Connect to best (top score)"); best_btn.pack(side="left", padx=6)
    lock_var = tk.BooleanVar(value=False)
    auto_var = tk.BooleanVar(value=settings.get("auto_lock", True))
    login_var = tk.BooleanVar(value=os.path.exists(AUTOSTART_FILE))
    lock_chk = ttk.Checkbutton(row1, text="Lock to this AP (stop auto-switching)", variable=lock_var); lock_chk.pack(side="left", padx=12)
    ttk.Checkbutton(row1, text="Auto-lock to best", variable=auto_var,
                    command=lambda: on_auto()).pack(side="left", padx=6)
    ttk.Checkbutton(row1, text="Start at login (hidden)", variable=login_var,
                    command=lambda: on_login()).pack(side="left", padx=6)
    ttk.Button(row1, text="Quit", command=lambda: quit_app()).pack(side="right")
    status_var = tk.StringVar()
    ttk.Label(root, textvariable=status_var, relief="sunken", padding=(8, 4)).pack(fill="x", side="bottom")

    def set_status(s: str) -> None:
        status_var.set(time.strftime("%H:%M:%S") + "  " + s)
        log(s)

    def current_conn():
        cur = next((a for a in state["all"] if a.in_use), None)
        return (cur.ssid, cur.bssid) if cur else (None, None)

    def set_window_icon():
        key = "locked" if state["locked"] else "idle"
        if key in icons:
            root.iconphoto(True, icons[key])
        root.title(APP_NAME + (" - locked to " + state["locked"].bssid if state["locked"] else ""))

    def render() -> None:
        ssid, bssid = current_conn()
        current_var.set("Connected: %s  via  %s" % (ssid, bssid) if ssid else "Not connected")
        rows = sorted([a for a in state["all"] if a.ssid == ssid_var.get()], key=lambda a: -a.score)
        sel = tree.selection()
        sel_bssid = tree.item(sel[0], "values")[1] if sel else None
        tree.delete(*tree.get_children())
        for i, a in enumerate(rows):
            locked = state["locked"]
            mark = "LOCK" if locked and locked.bssid == a.bssid else ("BEST" if i == 0 else "")
            tags = (["best"] if i == 0 else []) + (["connected"] if a.bssid == bssid else [])
            iid = tree.insert("", "end", tags=tags, values=(
                mark, a.bssid, a.band, a.channel, "%d%%" % a.signal_pct, "%d dBm" % a.rssi,
                "~%s m" % ("%.1f" % a.dist_m if a.dist_m < 10 else "%.0f" % a.dist_m),
                a.stations if a.stations >= 0 else "n/a",
                "%d%%" % a.util_pct if a.load_measured else "~%d%% (est.)" % a.load_pct,
                a.aps_near_channel, "%.0f" % a.score))
            if a.bssid == sel_bssid:
                tree.selection_set(iid)
        set_window_icon()

    def refresh_ssids() -> None:
        ssid, _ = current_conn()
        counts = {}
        for a in state["all"]:
            if a.ssid:
                counts[a.ssid] = counts.get(a.ssid, 0) + 1
        ssids = sorted(counts, key=lambda s: (s != ssid, -counts[s], s))
        ssid_box["values"] = ssids
        if ssid_var.get() not in ssids:
            ssid_var.set(ssid if ssid in ssids else (ssids[0] if ssids else ""))
        render()

    # ---- background work (subprocess calls happen off the Tk thread)
    def start_scan(rescan: bool = True, quiet: bool = False) -> None:
        """quiet: routine background refresh, so don't touch the status bar or the log."""
        if state["scanning"]:
            return
        state["scanning"] = True
        scan_btn.state(["disabled"])
        if not quiet:
            set_status("Scanning...")

        def work():
            try:
                if rescan:
                    nm.rescan(); time.sleep(4)
                results.put(("scan", (nm.scan(), quiet)))
            except Exception as e:   # noqa: BLE001 - shown to the user
                results.put(("scan_error", str(e)))
        threading.Thread(target=work, daemon=True).start()

    def connect(ap: AP, user_action: bool) -> None:
        if user_action and lock_var.get():
            state["locked"] = ap
        state["last_lock_attempt"] = time.time()
        set_status("Connecting to %s (%s, ch %d)..." % (ap.bssid, ap.band, ap.channel))

        def work():
            try:
                nm.connect(ap); results.put(("connected", ap))
            except Exception as e:   # noqa: BLE001
                results.put(("connect_error", str(e)))
        threading.Thread(target=work, daemon=True).start()

    def poll() -> None:
        try:
            while True:
                kind, val = results.get_nowait()
                if kind == "scan":
                    val, quiet = val
                    state["scanning"] = False; scan_btn.state(["!disabled"]); state["last_scan"] = time.time()
                    state["all"] = val
                    if state["locked"]:   # keep locked AP data fresh
                        fresh = next((a for a in val if a.bssid == state["locked"].bssid), None)
                        if fresh:
                            state["locked"] = fresh
                    refresh_ssids()
                    if not quiet:
                        set_status("Scan complete: %d access points." % len(val))
                    run_startup_auto_lock()
                    check_auto_relock()
                elif kind == "scan_error":
                    state["scanning"] = False; scan_btn.state(["!disabled"]); state["last_scan"] = time.time()
                    set_status("Scan failed: " + val)
                elif kind == "connected":
                    set_status("Connected to %s." % val.bssid); start_scan(rescan=False, quiet=True)
                elif kind == "connect_error":
                    set_status("Connect failed: " + val)
        except queue.Empty:
            pass
        if state["show_flag"]:
            state["show_flag"] = False; show_window()
        root.after(200, poll)

    # ---- locking
    def lock_to(ap: AP, msg: str) -> None:
        state["locked"] = ap; state["reconnects"] = 0
        lock_var.set(True)
        _, bssid = current_conn()
        if bssid != ap.bssid:
            connect(ap, False)
        set_status(msg + "%s (%s, ch %d, score %.0f). Closing the window keeps it running in the background."
                   % (ap.bssid, ap.band, ap.channel, ap.score))
        render()

    def on_lock() -> None:
        if not lock_var.get():
            state["locked"] = None; set_status("Lock off. NetworkManager will roam on its own again."); render(); return
        sel = tree.selection()
        target = None
        if sel:
            b = tree.item(sel[0], "values")[1]
            target = next((a for a in state["all"] if a.bssid == b), None)
        if target is None:
            _, bssid = current_conn()
            target = next((a for a in state["all"] if a.bssid == bssid), None)
        if target is None:
            lock_var.set(False); set_status("Select an access point to lock to."); return
        lock_to(target, "Locked to ")
    lock_chk.configure(command=on_lock)

    def auto_lock(msg: str) -> None:
        ssid, bssid = current_conn()
        if not ssid:
            set_status("Auto-lock waiting: not connected to Wi-Fi."); state["auto_pending"] = True; return
        t = pick_auto_lock_target(state["all"], ssid, bssid)
        if t:
            ssid_var.set(ssid); lock_to(t, msg)

    def run_startup_auto_lock() -> None:
        if not state["auto_pending"]:
            return
        state["auto_pending"] = False
        if auto_var.get() and state["locked"] is None:
            auto_lock("Auto-locked to ")

    def check_auto_relock() -> None:
        if auto_var.get() and state["locked"] is not None:
            t = should_relock(state["all"], state["locked"])
            if t:
                lock_to(t, "Signal from old AP got weak, moved lock to ")

    def on_auto() -> None:
        settings["auto_lock"] = auto_var.get(); save_settings(settings)
        if auto_var.get() and state["locked"] is None:
            auto_lock("Auto-locked to ")

    def on_login() -> None:
        try:
            set_autostart(login_var.get())
            set_status("Will start at login, hidden." if login_var.get() else "Won't start at login.")
        except OSError as e:
            set_status("Couldn't change login setting: %s" % e)

    def connect_selected(_e=None) -> None:
        sel = tree.selection()
        if not sel:
            set_status("Select an access point first."); return
        b = tree.item(sel[0], "values")[1]
        ap = next((a for a in state["all"] if a.bssid == b), None)
        if ap:
            connect(ap, True)

    def connect_best() -> None:
        cands = [a for a in state["all"] if a.ssid == ssid_var.get()]
        if not cands:
            set_status("No access points for this network."); return
        connect(max(cands, key=lambda a: a.score), True)

    def tick() -> None:
        locked = state["locked"]
        if locked is not None and not state["scanning"]:
            _, bssid = current_conn()
            if bssid != locked.bssid and time.time() - state["last_lock_attempt"] > 15:
                state["reconnects"] += 1
                set_status("Switched to %s; pulling back to %s (re-locks so far: %d)"
                           % (bssid or "disconnected", locked.bssid, state["reconnects"]))
                connect(locked, False)
        visible = root.state() != "withdrawn"
        if state["auto_pending"] and time.time() - state["last_scan"] > 10:
            start_scan(rescan=False, quiet=True)
        elif time.time() - state["last_scan"] > (4 if locked is not None else 15 if visible else 30):
            start_scan(rescan=False, quiet=True)   # cached list is cheap; NetworkManager rescans on its own
        root.after(5000, tick)

    def show_window() -> None:
        root.deiconify(); root.lift(); root.focus_force()

    def on_close() -> None:
        if state["locked"] is not None:
            root.withdraw()
            log("Window closed; still locked to %s in the background." % state["locked"].bssid)
        else:
            quit_app()

    def quit_app() -> None:
        log("Quit."); root.destroy()

    scan_btn.configure(command=lambda: start_scan(True))
    connect_btn.configure(command=connect_selected)
    best_btn.configure(command=connect_best)
    tree.bind("<Double-1>", connect_selected)
    ssid_box.bind("<<ComboboxSelected>>", lambda _e: render())
    root.protocol("WM_DELETE_WINDOW", on_close)
    signal.signal(signal.SIGUSR1, lambda *_: state.__setitem__("show_flag", True))

    err = nm.available()
    if err:
        if background:
            log(err)
        else:
            messagebox.showerror(APP_NAME, err)
        root.destroy(); return
    if background:
        root.withdraw()
    log("---- start " + ("(login, background)" if background else "(manual)"))
    start_scan(rescan=False)
    root.after(200, poll)
    root.after(5000, tick)
    root.mainloop()


def main() -> None:
    args = sys.argv[1:]
    if "--install" in args:
        install_launcher(); return
    if "--help" in args or "-h" in args:
        print(__doc__); return
    if not claim_single_instance():
        print("Already running; asked it to show its window.")
        return
    run_gui(background="--background" in args)


if __name__ == "__main__":
    main()
