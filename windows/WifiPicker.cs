// WiFi AP Picker - pick and lock onto a specific access point (BSSID) when many routers share one SSID.
// Uses the Windows Native WiFi API (wlanapi.dll). No admin rights needed except for the roaming buttons.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Linq;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

namespace WifiPicker
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct ConnParams
    {
        public int Mode;                       // WLAN_CONNECTION_MODE: 0 = profile
        [MarshalAs(UnmanagedType.LPWStr)] public string Profile;
        public IntPtr Ssid;                    // PDOT11_SSID
        public IntPtr BssidList;               // PDOT11_BSSID_LIST
        public int BssType;                    // 1 = infrastructure
        public uint Flags;
    }

    class Bss
    {
        public string Ssid = "";
        public string Bssid = "";
        public byte[] Mac = new byte[6];
        public int Rssi, Quality, FreqMHz, Channel;
        public string Band = "";
        public int Stations = -1;   // from BSS Load element, -1 = AP doesn't advertise it
        public int UtilPct = -1;    // channel utilization %, -1 = unknown
        public int ApsNearChannel;  // all APs (any SSID) on same/overlapping channel
        public int LoadPct;         // measured or estimated
        public bool LoadMeasured;
        public double DistM;
        public double Score;
    }

    class Conn
    {
        public bool Connected;
        public string Ssid = "", Bssid = "", Profile = "";
    }

    static class Wlan
    {
        [DllImport("wlanapi.dll")] static extern uint WlanOpenHandle(uint ver, IntPtr res, out uint negVer, out IntPtr handle);
        [DllImport("wlanapi.dll")] static extern uint WlanCloseHandle(IntPtr h, IntPtr res);
        [DllImport("wlanapi.dll")] static extern uint WlanEnumInterfaces(IntPtr h, IntPtr res, out IntPtr list);
        [DllImport("wlanapi.dll")] static extern uint WlanScan(IntPtr h, ref Guid g, IntPtr ssid, IntPtr ie, IntPtr res);
        [DllImport("wlanapi.dll")] static extern uint WlanGetNetworkBssList(IntPtr h, ref Guid g, IntPtr ssid, int bssType, bool secOnly, IntPtr res, out IntPtr list);
        [DllImport("wlanapi.dll")] static extern uint WlanGetAvailableNetworkList(IntPtr h, ref Guid g, uint flags, IntPtr res, out IntPtr list);
        [DllImport("wlanapi.dll")] static extern uint WlanQueryInterface(IntPtr h, ref Guid g, int opcode, IntPtr res, out uint size, out IntPtr data, IntPtr opType);
        [DllImport("wlanapi.dll")] static extern uint WlanConnect(IntPtr h, ref Guid g, ref ConnParams p, IntPtr res);
        [DllImport("wlanapi.dll")] static extern void WlanFreeMemory(IntPtr p);

        static IntPtr handle = IntPtr.Zero;
        public static Guid Iface;
        public static string IfaceDesc = "";

        // Test hook: WIFIPICKER_TEST_FAIL_OPENS=N makes the first N Open() calls fail, to simulate
        // Windows starting the app before the Wi-Fi service/adapter is ready.
        static int simulatedFailures = ParseInt(Environment.GetEnvironmentVariable("WIFIPICKER_TEST_FAIL_OPENS"));
        static int ParseInt(string s) { int v; return int.TryParse(s, out v) ? v : 0; }

        public static void Open()
        {
            Close();
            if (simulatedFailures > 0) { simulatedFailures--; throw new Exception("No Wi-Fi adapter found (simulated)."); }
            try
            {
                uint neg;
                Check(WlanOpenHandle(2, IntPtr.Zero, out neg, out handle), "WlanOpenHandle");
                IntPtr list;
                Check(WlanEnumInterfaces(handle, IntPtr.Zero, out list), "WlanEnumInterfaces");
                try
                {
                    int n = Marshal.ReadInt32(list, 0);
                    if (n == 0) throw new Exception("No Wi-Fi adapter found.");
                    // WLAN_INTERFACE_INFO: GUID(16) + WCHAR[256] + state(4) = 532 bytes, array starts at offset 8
                    IntPtr first = list + 8;
                    byte[] g = new byte[16];
                    Marshal.Copy(first, g, 0, 16);
                    Iface = new Guid(g);
                    IfaceDesc = Marshal.PtrToStringUni(first + 16);
                }
                finally { WlanFreeMemory(list); }
            }
            catch { Close(); throw; }
        }

        public static bool IsOpen { get { return handle != IntPtr.Zero; } }

        public static void Close()
        {
            if (handle != IntPtr.Zero) WlanCloseHandle(handle, IntPtr.Zero);
            handle = IntPtr.Zero;
        }

        static void Check(uint rc, string what)
        {
            if (rc != 0) throw new Exception(what + " failed: " + new Win32Exception((int)rc).Message + " (" + rc + ")");
        }

        public static void Scan()
        {
            Guid g = Iface;
            Check(WlanScan(handle, ref g, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero), "WlanScan");
        }

        public static List<Bss> GetBssList()
        {
            Guid g = Iface;
            IntPtr list;
            Check(WlanGetNetworkBssList(handle, ref g, IntPtr.Zero, 3 /*any*/, false, IntPtr.Zero, out list), "WlanGetNetworkBssList");
            var result = new List<Bss>();
            try
            {
                int n = Marshal.ReadInt32(list, 4);
                for (int i = 0; i < n; i++)
                {
                    IntPtr e = list + 8 + i * 360;   // sizeof(WLAN_BSS_ENTRY) = 360
                    var b = new Bss();
                    int ssidLen = Math.Min(32, Marshal.ReadInt32(e, 0));
                    byte[] ssid = new byte[ssidLen];
                    Marshal.Copy(e + 4, ssid, 0, ssidLen);
                    b.Ssid = Encoding.UTF8.GetString(ssid);
                    Marshal.Copy(e + 40, b.Mac, 0, 6);
                    b.Bssid = string.Join(":", b.Mac.Select(x => x.ToString("x2")));
                    b.Rssi = Marshal.ReadInt32(e, 56);
                    b.Quality = Marshal.ReadInt32(e, 60);
                    b.FreqMHz = Marshal.ReadInt32(e, 92) / 1000;
                    SetChannel(b);
                    int ieOff = Marshal.ReadInt32(e, 352);
                    int ieSize = Marshal.ReadInt32(e, 356);
                    if (ieSize > 0)
                    {
                        byte[] ies = new byte[ieSize];
                        Marshal.Copy(e + ieOff, ies, 0, ieSize);
                        ParseIes(b, ies);
                    }
                    result.Add(b);
                }
            }
            finally { WlanFreeMemory(list); }
            return result;
        }

        static void SetChannel(Bss b)
        {
            int f = b.FreqMHz;
            if (f >= 2412 && f <= 2484) { b.Band = "2.4 GHz"; b.Channel = f == 2484 ? 14 : (f - 2407) / 5; }
            else if (f >= 5150 && f < 5925) { b.Band = "5 GHz"; b.Channel = (f - 5000) / 5; }
            else if (f >= 5925) { b.Band = "6 GHz"; b.Channel = (f - 5950) / 5; }
            else { b.Band = "?"; b.Channel = 0; }
        }

        static void ParseIes(Bss b, byte[] ies)
        {
            int p = 0;
            while (p + 2 <= ies.Length)
            {
                int id = ies[p], len = ies[p + 1];
                if (p + 2 + len > ies.Length) break;
                if (id == 11 && len >= 3) // BSS Load element: station count (2), channel utilization (1, of 255)
                {
                    b.Stations = ies[p + 2] | (ies[p + 3] << 8);
                    b.UtilPct = (int)Math.Round(ies[p + 4] * 100.0 / 255.0);
                }
                p += 2 + len;
            }
        }

        public static Conn GetCurrent()
        {
            var c = new Conn();
            Guid g = Iface;
            uint size; IntPtr data;
            uint rc = WlanQueryInterface(handle, ref g, 7 /*current_connection*/, IntPtr.Zero, out size, out data, IntPtr.Zero);
            if (rc != 0) return c; // not connected
            try
            {
                c.Connected = Marshal.ReadInt32(data, 0) == 1;
                c.Profile = Marshal.PtrToStringUni(data + 8);
                IntPtr assoc = data + 520;
                int ssidLen = Math.Min(32, Marshal.ReadInt32(assoc, 0));
                byte[] ssid = new byte[ssidLen];
                Marshal.Copy(assoc + 4, ssid, 0, ssidLen);
                c.Ssid = Encoding.UTF8.GetString(ssid);
                byte[] mac = new byte[6];
                Marshal.Copy(assoc + 40, mac, 0, 6);
                c.Bssid = string.Join(":", mac.Select(x => x.ToString("x2")));
            }
            finally { WlanFreeMemory(data); }
            return c;
        }

        // Finds the saved Wi-Fi profile name for an SSID (usually the SSID itself).
        public static string FindProfile(string ssid)
        {
            Guid g = Iface;
            IntPtr list;
            if (WlanGetAvailableNetworkList(handle, ref g, 0, IntPtr.Zero, out list) != 0) return null;
            try
            {
                int n = Marshal.ReadInt32(list, 0);
                for (int i = 0; i < n; i++)
                {
                    IntPtr e = list + 8 + i * 628;   // sizeof(WLAN_AVAILABLE_NETWORK) = 628
                    string profile = Marshal.PtrToStringUni(e);
                    int len = Math.Min(32, Marshal.ReadInt32(e, 512));
                    byte[] s = new byte[len];
                    Marshal.Copy(e + 516, s, 0, len);
                    if (Encoding.UTF8.GetString(s) == ssid && !string.IsNullOrEmpty(profile)) return profile;
                }
            }
            finally { WlanFreeMemory(list); }
            return null;
        }

        public static void ConnectTo(string profile, byte[] mac)
        {
            // DOT11_BSSID_LIST with one entry: NDIS header(4) + num(4) + total(4) + mac(6) + pad(2) = 20 bytes
            byte[] buf = new byte[20];
            buf[0] = 0x80; buf[1] = 1; buf[2] = 20; buf[3] = 0;
            BitConverter.GetBytes(1u).CopyTo(buf, 4);
            BitConverter.GetBytes(1u).CopyTo(buf, 8);
            Array.Copy(mac, 0, buf, 12, 6);
            IntPtr p = Marshal.AllocHGlobal(20);
            try
            {
                Marshal.Copy(buf, 0, p, 20);
                var cp = new ConnParams { Mode = 0, Profile = profile, Ssid = IntPtr.Zero, BssidList = p, BssType = 1, Flags = 0 };
                Guid g = Iface;
                Check(WlanConnect(handle, ref g, ref cp, IntPtr.Zero), "WlanConnect");
            }
            finally { Marshal.FreeHGlobal(p); }
        }
    }

    class MainForm : Form
    {
        ComboBox cboSsid = new ComboBox();
        Button btnScan = new Button();
        Label lblCurrent = new Label();
        ListView lv = new ListView();
        Button btnConnect = new Button();
        Button btnBest = new Button();
        CheckBox chkLock = new CheckBox();
        CheckBox chkAuto = new CheckBox();
        bool autoLockPending = true;   // run auto-lock once after the first scan
        bool suppressLockEvent;
        Button btnRoamLow = new Button();
        Button btnRoamDefault = new Button();
        Label lblStatus = new Label();
        Label lblHelp = new Label();
        Timer scanWait = new Timer();
        Timer tick = new Timer();
        NotifyIcon tray = new NotifyIcon();

        List<Bss> all = new List<Bss>();
        Bss locked;            // AP we keep the laptop on
        DateTime lastLockAttempt = DateTime.MinValue;
        int lockReconnects;
        int sortCol = -1; bool sortAsc;
        Font bold;

        const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
        const string RunName = "WifiPicker";
        CheckBox chkStartup = new CheckBox();
        bool startInTray;

        // Icons are embedded in the exe (see make-icons.ps1). Tray: plain Wi-Fi when idle, green padlock badge when locked.
        static Icon LoadIcon(string name, Size size)
        {
            using (var s = System.Reflection.Assembly.GetExecutingAssembly().GetManifestResourceStream("WifiPicker." + name))
            {
                if (s == null) return SystemIcons.Application;
                return size.IsEmpty ? new Icon(s) : new Icon(s, size);
            }
        }
        Icon trayIdle = LoadIcon("app.ico", SystemInformation.SmallIconSize);
        Icon trayLocked = LoadIcon("locked.ico", SystemInformation.SmallIconSize);

        public void ShowFromTray()
        {
            Show(); ShowInTaskbar = true; WindowState = FormWindowState.Normal; Activate(); tray.Visible = false;
        }

        static bool IsAutostartOn()
        {
            using (var k = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(RunKey))
                return k != null && k.GetValue(RunName) != null;
        }

        static void SetAutostart(bool on)
        {
            using (var k = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(RunKey))
            {
                if (on) k.SetValue(RunName, "\"" + Application.ExecutablePath + "\" /tray");
                else if (k.GetValue(RunName) != null) k.DeleteValue(RunName);
            }
        }

        public MainForm(bool trayStart)
        {
            startInTray = trayStart;
            if (startInTray) { ShowInTaskbar = false; WindowState = FormWindowState.Minimized; }
            Text = "WiFi AP Picker";
            Width = 1060; Height = 600;
            MinimumSize = new Size(820, 400);
            Font = new Font("Segoe UI", 9.5f);
            StartPosition = FormStartPosition.CenterScreen;
            Icon = LoadIcon("app.ico", Size.Empty);

            var top = new FlowLayoutPanel { Dock = DockStyle.Top, Height = 44, Padding = new Padding(8, 8, 8, 0), WrapContents = false };
            top.Controls.Add(new Label { Text = "Network (SSID):", AutoSize = true, Margin = new Padding(0, 6, 4, 0) });
            cboSsid.DropDownStyle = ComboBoxStyle.DropDownList; cboSsid.Width = 230;
            cboSsid.SelectedIndexChanged += delegate { Render(); };
            top.Controls.Add(cboSsid);
            btnScan.Text = "Scan now"; btnScan.AutoSize = true; btnScan.Click += delegate { StartScan(); };
            top.Controls.Add(btnScan);
            lblCurrent.AutoSize = true; lblCurrent.Margin = new Padding(16, 6, 0, 0);
            top.Controls.Add(lblCurrent);

            lv.Dock = DockStyle.Fill; lv.View = View.Details; lv.FullRowSelect = true; lv.MultiSelect = false; lv.HideSelection = false;
            lv.GridLines = true;
            string[] cols = { "", "Access point (BSSID)", "Band", "Ch", "Signal", "RSSI", "Est. distance", "Clients", "Channel busy", "APs on channel", "Score" };
            int[] widths = { 50, 160, 70, 45, 70, 75, 95, 65, 110, 105, 65 };
            for (int i = 0; i < cols.Length; i++) lv.Columns.Add(cols[i], widths[i]);
            lv.ColumnClick += (s, e) => { if (sortCol == e.Column) sortAsc = !sortAsc; else { sortCol = e.Column; sortAsc = false; } Render(); };
            lv.DoubleClick += delegate { ConnectSelected(); };

            var bottom = new Panel { Dock = DockStyle.Bottom, Height = 112 };
            var row1 = new FlowLayoutPanel { Dock = DockStyle.Top, Height = 40, Padding = new Padding(8, 6, 8, 0), WrapContents = false };
            btnConnect.Text = "Connect to selected"; btnConnect.AutoSize = true; btnConnect.Click += delegate { ConnectSelected(); };
            btnBest.Text = "Connect to best (top score)"; btnBest.AutoSize = true; btnBest.Click += delegate { ConnectBest(); };
            chkLock.Text = "Lock to this AP (stop auto-switching)"; chkLock.AutoSize = true; chkLock.Margin = new Padding(16, 6, 0, 0);
            chkLock.CheckedChanged += delegate { OnLockChanged(); };
            chkAuto.Text = "Auto-lock to best"; chkAuto.AutoSize = true; chkAuto.Margin = new Padding(16, 6, 0, 0);
            chkAuto.Checked = LoadAutoSetting();
            chkAuto.CheckedChanged += delegate
            {
                SaveAutoSetting(chkAuto.Checked);
                if (chkAuto.Checked && locked == null) AutoLock("Auto-locked to ");
            };
            new ToolTip().SetToolTip(chkAuto, "On startup, lock to the best access point. If you walk away from it, move the lock to the new best one.");
            row1.Controls.AddRange(new Control[] { btnConnect, btnBest, chkLock, chkAuto });
            var row2 = new FlowLayoutPanel { Dock = DockStyle.Top, Height = 36, Padding = new Padding(8, 2, 8, 0), WrapContents = false };
            btnRoamLow.Text = "Set Windows roaming to Lowest (admin)"; btnRoamLow.AutoSize = true;
            btnRoamLow.Click += delegate { SetRoaming("0", "Lowest"); };
            btnRoamDefault.Text = "Restore default roaming (admin)"; btnRoamDefault.AutoSize = true;
            btnRoamDefault.Click += delegate { SetRoaming("2", "Medium"); };
            chkStartup.Text = "Start with Windows (in tray)"; chkStartup.AutoSize = true; chkStartup.Margin = new Padding(16, 6, 0, 0);
            try { chkStartup.Checked = IsAutostartOn(); } catch { }
            chkStartup.CheckedChanged += delegate
            {
                try { SetAutostart(chkStartup.Checked); SetStatus(chkStartup.Checked ? "Will start with Windows, in the tray." : "Won't start with Windows."); }
                catch (Exception ex) { SetStatus("Couldn't change startup setting: " + ex.Message); }
            };
            row2.Controls.AddRange(new Control[] { btnRoamLow, btnRoamDefault, chkStartup });
            lblStatus.Dock = DockStyle.Bottom; lblStatus.Height = 30; lblStatus.Padding = new Padding(10, 6, 0, 0);
            lblStatus.BackColor = SystemColors.ControlLight;
            bottom.Controls.Add(row2); bottom.Controls.Add(row1); bottom.Controls.Add(lblStatus);

            lblHelp.Dock = DockStyle.Top; lblHelp.Height = 22; lblHelp.Padding = new Padding(10, 2, 0, 0);
            lblHelp.ForeColor = SystemColors.GrayText;
            lblHelp.Text = "Green = recommended. Bold = connected now. Score = 60% signal + 40% free airtime (+5 for 5/6 GHz). " +
                           "Distance is a rough guess from signal. Double-click a row to connect.";

            Controls.Add(lv);
            Controls.Add(lblHelp);
            Controls.Add(top);
            Controls.Add(bottom);

            scanWait.Interval = 4500;
            scanWait.Tick += delegate { scanWait.Stop(); btnScan.Enabled = true; Refresh2(); SetStatus("Scan complete."); RunStartupAutoLock(); };
            tick.Interval = 5000;
            tick.Tick += delegate { OnTick(); };

            tray.Icon = trayIdle; tray.Text = "WiFi AP Picker - not locked"; tray.Visible = false;
            tray.DoubleClick += delegate { ShowFromTray(); };
            var menu = new ContextMenuStrip();
            menu.Items.Add("Show", null, delegate { ShowFromTray(); });
            menu.Items.Add("Exit", null, delegate { tray.Visible = false; Application.Exit(); });
            tray.ContextMenuStrip = menu;
            Resize += delegate
            {
                if (WindowState == FormWindowState.Minimized && locked != null)
                {
                    Hide(); tray.Visible = true;
                    tray.ShowBalloonTip(3000, "WiFi AP Picker", "Still keeping you on " + locked.Bssid + ". Double-click to open.", ToolTipIcon.Info);
                }
            };

            // At login Windows can start us before the Wi-Fi service/adapter is ready.
            // Instead of quitting, keep retrying every 5 s until it is.
            openRetry.Interval = 5000;
            openRetry.Tick += delegate { TryInit(); };
            Load += delegate { TryInit(); };
            Shown += delegate
            {
                if (startInTray) { Hide(); tray.Visible = true; }
            };
            FormClosed += delegate { tray.Visible = false; Wlan.Close(); };
        }

        Timer openRetry = new Timer();
        int openAttempts;

        void TryInit()
        {
            openAttempts++;
            try { Wlan.Open(); }
            catch (Exception ex)
            {
                SetStatus("Waiting for Wi-Fi adapter (attempt " + openAttempts + "): " + ex.Message);
                openRetry.Start();
                return;
            }
            openRetry.Stop();
            SetStatus("Adapter ready after " + openAttempts + " attempt(s): " + Wlan.IfaceDesc);
            Refresh2();
            StartScan();
            if (!scanWait.Enabled) RunStartupAutoLock(); // scan refused: use cached results
            tick.Start();
        }

        void SetStatus(string s)
        {
            lblStatus.Text = DateTime.Now.ToString("HH:mm:ss") + "  " + s;
            Log.Write(s);
        }

        void StartScan()
        {
            try { Wlan.Scan(); btnScan.Enabled = false; SetStatus("Scanning..."); scanWait.Start(); }
            catch (Exception ex) { SetStatus(ex.Message); }
        }

        void Refresh2()
        {
            try { all = Wlan.GetBssList(); }
            catch (Exception ex) { SetStatus(ex.Message); return; }
            Analyze(all);

            var cur = Wlan.GetCurrent();
            string prevSel = cboSsid.SelectedItem as string;
            var ssids = all.Where(b => b.Ssid.Length > 0).GroupBy(b => b.Ssid)
                           .OrderByDescending(g => g.Key == cur.Ssid).ThenByDescending(g => g.Count()).ThenBy(g => g.Key)
                           .Select(g => g.Key).ToList();
            cboSsid.BeginUpdate();
            cboSsid.Items.Clear();
            foreach (var s in ssids) cboSsid.Items.Add(s);
            string want = prevSel ?? (cur.Connected ? cur.Ssid : null);
            if (want != null && ssids.Contains(want)) cboSsid.SelectedItem = want;
            else if (cboSsid.Items.Count > 0) cboSsid.SelectedIndex = 0;
            cboSsid.EndUpdate();
            Render();
        }

        static void Analyze(List<Bss> list)
        {
            foreach (var b in list)
            {
                // Count APs whose channel overlaps (2.4 GHz channels overlap within +-4; 5/6 GHz treated as same-channel only)
                b.ApsNearChannel = list.Count(o => o.Band == b.Band &&
                    (b.Band == "2.4 GHz" ? Math.Abs(o.Channel - b.Channel) <= 4 : o.Channel == b.Channel));

                if (b.UtilPct >= 0) { b.LoadPct = b.UtilPct; b.LoadMeasured = true; }
                else
                {
                    int est = (b.ApsNearChannel - 1) * 12 + (b.Band == "2.4 GHz" ? 20 : 0);
                    b.LoadPct = Math.Max(0, Math.Min(100, est));
                    b.LoadMeasured = false;
                }
                if (b.Stations >= 0) b.LoadPct = Math.Max(b.LoadPct, Math.Min(100, b.Stations * 2));

                double refDbm = b.Band == "2.4 GHz" ? -40 : (b.Band == "5 GHz" ? -46 : -48); // RSSI at 1 m
                b.DistM = Math.Pow(10, (refDbm - b.Rssi) / 30.0);                              // indoor path-loss exponent 3
                double signal = Math.Max(0, Math.Min(100, (b.Rssi + 90) * 2.0));              // -90 dBm=0, -40 dBm=100
                b.Score = Math.Round(0.6 * signal + 0.4 * (100 - b.LoadPct) + (b.Band == "2.4 GHz" ? 0 : 5));
            }
        }

        List<Bss> Current()
        {
            string ssid = cboSsid.SelectedItem as string;
            return all.Where(b => b.Ssid == ssid).ToList();
        }

        void Render()
        {
            var cur = Wlan.GetCurrent();
            lblCurrent.Text = cur.Connected ? "Connected: " + cur.Ssid + "  via  " + cur.Bssid : "Not connected";

            var rows = Current();
            Bss best = rows.OrderByDescending(b => b.Score).FirstOrDefault();
            Func<Bss, IComparable> key;
            switch (sortCol)
            {
                case 1: key = b => b.Bssid; break;
                case 2: key = b => b.Band; break;
                case 3: key = b => b.Channel; break;
                case 4: case 5: case 6: key = b => b.Rssi; break;
                case 7: key = b => b.Stations; break;
                case 8: key = b => b.LoadPct; break;
                case 9: key = b => b.ApsNearChannel; break;
                default: key = b => b.Score; break;
            }
            rows = (sortCol < 0 || !sortAsc) ? rows.OrderByDescending(key).ToList() : rows.OrderBy(key).ToList();

            string selBssid = lv.SelectedItems.Count > 0 ? ((Bss)lv.SelectedItems[0].Tag).Bssid : null;
            lv.BeginUpdate();
            lv.Items.Clear();
            foreach (var b in rows)
            {
                string mark = (locked != null && locked.Bssid == b.Bssid) ? "LOCK" : (b == best ? "BEST" : "");
                var it = new ListViewItem(new[] {
                    mark, b.Bssid, b.Band, b.Channel.ToString(), b.Quality + "%", b.Rssi + " dBm",
                    "~" + (b.DistM < 10 ? b.DistM.ToString("0.0") : b.DistM.ToString("0")) + " m",
                    b.Stations >= 0 ? b.Stations.ToString() : "n/a",
                    b.LoadMeasured ? b.UtilPct + "%" : "~" + b.LoadPct + "% (est.)",
                    b.ApsNearChannel.ToString(), b.Score.ToString("0") });
                it.Tag = b;
                it.UseItemStyleForSubItems = true;
                if (b == best) it.BackColor = Color.FromArgb(200, 240, 200);
                if (cur.Connected && cur.Bssid == b.Bssid) it.Font = bold ?? (bold = new Font(lv.Font, FontStyle.Bold));
                lv.Items.Add(it);
                if (b.Bssid == selBssid) it.Selected = true;
            }
            lv.EndUpdate();
        }

        void ConnectSelected()
        {
            if (lv.SelectedItems.Count == 0) { SetStatus("Select an access point first."); return; }
            ConnectTo((Bss)lv.SelectedItems[0].Tag, true);
        }

        void ConnectBest()
        {
            var best = Current().OrderByDescending(b => b.Score).FirstOrDefault();
            if (best == null) { SetStatus("No access points for this network."); return; }
            ConnectTo(best, true);
        }

        bool ConnectTo(Bss b, bool userAction)
        {
            string profile = Wlan.FindProfile(b.Ssid);
            var cur = Wlan.GetCurrent();
            if (profile == null && cur.Ssid == b.Ssid) profile = cur.Profile;
            if (profile == null)
            {
                SetStatus("No saved profile for '" + b.Ssid + "'. Connect to it once using the normal Windows Wi-Fi menu, then try again.");
                return false;
            }
            try
            {
                Wlan.ConnectTo(profile, b.Mac);
                if (userAction && chkLock.Checked) locked = b;
                SetStatus("Connecting to " + b.Bssid + " (" + b.Band + ", ch " + b.Channel + ")...");
                lastLockAttempt = DateTime.Now;
                return true;
            }
            catch (Exception ex) { SetStatus(ex.Message); return false; }
        }

        void OnLockChanged()
        {
            if (suppressLockEvent) return;
            if (!chkLock.Checked)
            {
                locked = null; tray.Icon = trayIdle; tray.Text = "WiFi AP Picker - not locked";
                SetStatus("Lock off. Windows will roam on its own again."); Render(); return;
            }
            Bss target = lv.SelectedItems.Count > 0 ? (Bss)lv.SelectedItems[0].Tag : null;
            var cur = Wlan.GetCurrent();
            if (target == null && cur.Connected) target = all.FirstOrDefault(b => b.Bssid == cur.Bssid);
            if (target == null) { SetLockBox(false); SetStatus("Select an access point to lock to."); return; }
            LockTo(target, "Locked to ");
        }

        void SetLockBox(bool on) { suppressLockEvent = true; chkLock.Checked = on; suppressLockEvent = false; }

        void LockTo(Bss target, string msg)
        {
            locked = target;
            lockReconnects = 0;
            SetLockBox(true);
            var cur = Wlan.GetCurrent();
            if (!(cur.Connected && cur.Bssid == target.Bssid)) ConnectTo(target, false);
            tray.Icon = trayLocked; tray.Text = "WiFi AP Picker - locked to " + target.Bssid;
            SetStatus(msg + target.Bssid + " (" + target.Band + ", ch " + target.Channel + ", score " + target.Score +
                      "). Keep the app running; minimizing sends it to the tray.");
            Render();
        }

        void RunStartupAutoLock()
        {
            if (!autoLockPending) return;
            autoLockPending = false;
            if (chkAuto.Checked && locked == null) AutoLock("Auto-locked to ");
        }

        // Pick the best AP on the network you're connected to. Stays on the current AP unless
        // the best is clearly better (5+ points), so it doesn't drop the connection for nothing.
        void AutoLock(string msg)
        {
            var cur = Wlan.GetCurrent();
            if (!cur.Connected) { SetStatus("Auto-lock waiting: not connected to Wi-Fi."); autoLockPending = true; return; }
            var rows = all.Where(b => b.Ssid == cur.Ssid).ToList();
            if (rows.Count == 0) return;
            if ((cboSsid.SelectedItem as string) != cur.Ssid && cboSsid.Items.Contains(cur.Ssid)) cboSsid.SelectedItem = cur.Ssid;
            var best = rows.OrderByDescending(b => b.Score).First();
            var mine = rows.FirstOrDefault(b => b.Bssid == cur.Bssid);
            var target = (mine != null && best.Score - mine.Score < 5) ? mine : best;
            LockTo(target, msg);
        }

        // In auto mode: if the locked AP has faded (you moved) and another is much better, move the lock.
        void CheckAutoRelock()
        {
            if (!chkAuto.Checked || locked == null) return;
            var rows = all.Where(b => b.Ssid == locked.Ssid).ToList();
            if (rows.Count == 0) return;
            var best = rows.OrderByDescending(b => b.Score).First();
            var now = rows.FirstOrDefault(b => b.Bssid == locked.Bssid);
            bool faded = now == null || now.Rssi < -75;
            if (faded && best.Bssid != locked.Bssid && best.Score - (now == null ? 0 : now.Score) >= 15)
                LockTo(best, "Signal from old AP got weak, moved lock to ");
        }

        static string SettingsFile
        {
            get { return System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "WifiPicker", "autolock.txt"); }
        }

        static bool LoadAutoSetting()
        {
            try { return !System.IO.File.Exists(SettingsFile) || System.IO.File.ReadAllText(SettingsFile).Trim() != "0"; }
            catch { return true; }
        }

        static void SaveAutoSetting(bool on)
        {
            try
            {
                System.IO.Directory.CreateDirectory(System.IO.Path.GetDirectoryName(SettingsFile));
                System.IO.File.WriteAllText(SettingsFile, on ? "1" : "0");
            }
            catch { }
        }

        int tickCount;
        void OnTick()
        {
            tickCount++;
            if (locked != null)
            {
                var cur = Wlan.GetCurrent();
                bool onIt = cur.Connected && cur.Bssid == locked.Bssid;
                if (!onIt && (DateTime.Now - lastLockAttempt).TotalSeconds > 15)
                {
                    lockReconnects++;
                    string from = cur.Connected ? cur.Bssid : "disconnected";
                    if (ConnectTo(locked, false))
                        SetStatus("Windows switched to " + from + "; pulling back to " + locked.Bssid + " (re-locks so far: " + lockReconnects + ")");
                }
            }
            if (tickCount % 3 == 0 && (Visible || (chkAuto.Checked && locked != null)))
            {
                Refresh2(); // refresh cached list every 15 s
                CheckAutoRelock();
            }
            if (autoLockPending && tickCount > 1) RunStartupAutoLock(); // e.g. Wi-Fi wasn't connected at startup
        }

        void SetRoaming(string value, string name)
        {
            string adapter = null;
            foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
                if (ni.Id.Trim('{', '}').Equals(Wlan.Iface.ToString(), StringComparison.OrdinalIgnoreCase)) adapter = ni.Name;
            if (adapter == null) { SetStatus("Could not find the Wi-Fi adapter name."); return; }
            string cmd = "try { Set-NetAdapterAdvancedProperty -Name '" + adapter.Replace("'", "''") +
                         "' -RegistryKeyword RoamAggressiveness -RegistryValue " + value + " -ErrorAction Stop; " +
                         "Write-Host 'Roaming aggressiveness set to " + name + ". The adapter restarts for a few seconds.' } " +
                         "catch { Write-Host ('Failed: ' + $_.Exception.Message + \"`nYour adapter may call this setting something else (Device Manager > adapter > Advanced).\") }; " +
                         "Start-Sleep 4";
            try
            {
                var psi = new ProcessStartInfo("powershell.exe", "-NoProfile -ExecutionPolicy Bypass -Command \"" + cmd.Replace("\"", "\\\"") + "\"");
                psi.Verb = "runas"; psi.UseShellExecute = true;
                Process.Start(psi);
                SetStatus("Asked Windows to set roaming aggressiveness to " + name + " (approve the admin prompt).");
            }
            catch (Exception ex) { SetStatus("Cancelled: " + ex.Message); }
        }
    }

    // Appends to %APPDATA%\WifiPicker\log.txt (kept under ~200 KB) so startup problems can be diagnosed.
    static class Log
    {
        public static readonly string FilePath = System.IO.Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "WifiPicker", "log.txt");

        public static void Write(string s)
        {
            try
            {
                System.IO.Directory.CreateDirectory(System.IO.Path.GetDirectoryName(FilePath));
                var fi = new System.IO.FileInfo(FilePath);
                if (fi.Exists && fi.Length > 200 * 1024)
                {
                    var lines = System.IO.File.ReadAllLines(FilePath);
                    System.IO.File.WriteAllLines(FilePath, lines.Skip(lines.Length / 2));
                }
                System.IO.File.AppendAllText(FilePath, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  " + s + Environment.NewLine);
            }
            catch { }
        }
    }

    static class Program
    {
        [DllImport("user32.dll")] static extern bool SetProcessDPIAware();

        [STAThread]
        static void Main(string[] args)
        {
            bool tray = args.Any(a => a.Equals("/tray", StringComparison.OrdinalIgnoreCase));
            Log.Write("---- start " + (tray ? "(Windows startup, tray)" : "(manual)") + " pid " + Process.GetCurrentProcess().Id);
            Application.ThreadException += (s, e) => Log.Write("CRASH (UI thread): " + e.Exception);
            AppDomain.CurrentDomain.UnhandledException += (s, e) => Log.Write("CRASH: " + e.ExceptionObject);
            bool created;
            using (var showSignal = new System.Threading.EventWaitHandle(false, System.Threading.EventResetMode.AutoReset,
                       @"Local\WifiPicker_Show", out created))
            {
                if (!created)
                {
                    // Already running (e.g. started with Windows): ask that copy to show its window, then exit.
                    if (!tray) showSignal.Set();
                    return;
                }
                try { SetProcessDPIAware(); } catch { }
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                var form = new MainForm(tray);
                var listener = new System.Threading.Thread(() =>
                {
                    while (true)
                    {
                        showSignal.WaitOne();
                        try { form.BeginInvoke(new Action(form.ShowFromTray)); } catch { return; }
                    }
                });
                listener.IsBackground = true;
                listener.Start();
                Application.Run(form);
            }
        }
    }
}
