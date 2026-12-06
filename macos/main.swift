// WiFi AP Picker for macOS.
// Lists every access point (BSSID) that shares a network name, scores them by signal and load,
// connects to the one you pick and keeps you on it (macOS otherwise roams between them).
// Uses CoreWLAN. macOS only reveals BSSIDs to apps with Location Services permission.
import AppKit
import CoreLocation
import CoreWLAN

// MARK: - Model

struct AP {
    var ssid = ""
    var bssid = ""
    var rssi = -100
    var channel = 0
    var band = "?"
    var stations = -1      // from the BSS Load element; -1 = AP doesn't advertise it
    var utilPct = -1       // channel utilization %, -1 = unknown
    var apsNearChannel = 0 // all APs (any SSID) on the same/overlapping channel
    var loadPct = 0
    var loadMeasured = false
    var distM = 0.0
    var score = 0.0
    var network: CWNetwork?

    var signalPct: Int { max(0, min(100, 2 * (rssi + 100))) }
}

func normalizeBssid(_ s: String) -> String {
    s.lowercased().split(separator: ":").map { $0.count == 1 ? "0" + $0 : String($0) }.joined(separator: ":")
}

func analyze(_ list: inout [AP]) {
    let snapshot = list
    for i in list.indices {
        var b = list[i]
        b.apsNearChannel = snapshot.filter {
            $0.band == b.band && (b.band == "2.4 GHz" ? abs($0.channel - b.channel) <= 4 : $0.channel == b.channel)
        }.count
        if b.utilPct >= 0 {
            b.loadPct = b.utilPct; b.loadMeasured = true
        } else {
            let est = (b.apsNearChannel - 1) * 12 + (b.band == "2.4 GHz" ? 20 : 0)
            b.loadPct = max(0, min(100, est)); b.loadMeasured = false
        }
        if b.stations >= 0 { b.loadPct = max(b.loadPct, min(100, b.stations * 2)) }
        let refDbm: Double = b.band == "2.4 GHz" ? -40 : (b.band == "5 GHz" ? -46 : -48) // RSSI at 1 m
        b.distM = pow(10, (refDbm - Double(b.rssi)) / 30.0)                                // indoor path-loss exponent 3
        let signal = max(0, min(100, Double(b.rssi + 90) * 2.0))                           // -90 dBm=0, -40 dBm=100
        b.score = (0.6 * signal + 0.4 * Double(100 - b.loadPct) + (b.band == "2.4 GHz" ? 0 : 5)).rounded()
        list[i] = b
    }
}

func parseBssLoad(_ data: Data?, into ap: inout AP) {
    guard let d = data else { return }
    let ies = [UInt8](d)
    var p = 0
    while p + 2 <= ies.count {
        let id = Int(ies[p]), len = Int(ies[p + 1])
        if p + 2 + len > ies.count { break }
        if id == 11 && len >= 3 { // BSS Load: station count (2, LE), channel utilization (1, of 255)
            ap.stations = Int(ies[p + 2]) | (Int(ies[p + 3]) << 8)
            ap.utilPct = Int((Double(ies[p + 4]) * 100.0 / 255.0).rounded())
        }
        p += 2 + len
    }
}

// MARK: - Logging

enum Log {
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("WiFiAPPicker.log")
    }()
    static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()

    static func write(_ s: String) {
        let line = fmt.string(from: Date()) + "  " + s + "\n"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 200 * 1024 {
            try? FileManager.default.removeItem(at: url)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.data(using: .utf8)!.write(to: url)
        }
    }
}

// MARK: - Wi-Fi

final class WiFi {
    let client = CWWiFiClient.shared()
    var iface: CWInterface? { client.interface() }
    var hiddenBssids = 0   // networks whose BSSID macOS withheld (no Location permission)

    func scan() throws -> [AP] {
        guard let i = iface else { throw NSError(domain: "WiFi", code: 1, userInfo: [NSLocalizedDescriptionKey: "No Wi-Fi interface found."]) }
        let nets = try i.scanForNetworks(withSSID: nil)
        var out: [AP] = []
        hiddenBssids = 0
        for n in nets {
            guard let b = n.bssid else { hiddenBssids += 1; continue }
            var ap = AP()
            ap.ssid = n.ssid ?? ""
            ap.bssid = normalizeBssid(b)
            ap.rssi = n.rssiValue
            ap.channel = n.wlanChannel?.channelNumber ?? 0
            switch n.wlanChannel?.channelBand.rawValue ?? 0 {
            case 1: ap.band = "2.4 GHz"
            case 2: ap.band = "5 GHz"
            case 3: ap.band = "6 GHz"
            default: ap.band = "?"
            }
            parseBssLoad(n.informationElementData, into: &ap)
            ap.network = n
            out.append(ap)
        }
        return out
    }

    var currentSsid: String? { iface?.ssid() }
    var currentBssid: String? { iface?.bssid().map(normalizeBssid) }

    func associate(_ ap: AP, password: String?) throws {
        guard let i = iface, let n = ap.network else {
            throw NSError(domain: "WiFi", code: 2, userInfo: [NSLocalizedDescriptionKey: "Access point not in the last scan."])
        }
        try i.associate(to: n, password: password)
    }

    func keychainPassword(for ap: AP) -> String? {
        guard let data = ap.network?.ssidData else { return nil }
        for domain in [CWKeychainDomain.system, CWKeychainDomain.user] {
            var pw: NSString?
            if CWKeychainFindWiFiPassword(domain, data, &pw) == errSecSuccess, let p = pw { return p as String }
        }
        return nil
    }

    func isOpen(_ ap: AP) -> Bool { ap.network?.supportsSecurity(.none) ?? false }
}

// MARK: - Autostart (LaunchAgent)

enum Autostart {
    static let label = "io.github.sarthak90210.wifi-ap-picker"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var isOn: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    static func set(_ on: Bool) throws {
        if on {
            guard let exe = Bundle.main.executablePath else { return }
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [exe, "--background"],
                "RunAtLoad": true,
                "ProcessType": "Interactive",
            ]
            try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL)
        } else if isOn {
            try FileManager.default.removeItem(at: plistURL)
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate, CLLocationManagerDelegate {
    let wifi = WiFi()
    let location = CLLocationManager()
    let background = CommandLine.arguments.contains("--background")
    let scanQueue = DispatchQueue(label: "scan")

    var window: NSWindow!
    var statusItem: NSStatusItem!
    let ssidPopup = NSPopUpButton()
    let scanButton = NSButton(title: "Scan now", target: nil, action: nil)
    let currentLabel = NSTextField(labelWithString: "")
    let table = NSTableView()
    let lockCheck = NSButton(checkboxWithTitle: "Lock to this AP (stop auto-switching)", target: nil, action: nil)
    let autoCheck = NSButton(checkboxWithTitle: "Auto-lock to best", target: nil, action: nil)
    let loginCheck = NSButton(checkboxWithTitle: "Start at login (menu bar only)", target: nil, action: nil)
    let statusLabel = NSTextField(labelWithString: "")

    var all: [AP] = []
    var rows: [AP] = []
    var locked: AP?
    var lastLockAttempt = Date.distantPast
    var lockReconnects = 0
    var autoLockPending = true
    var scanning = false
    var lastScan = Date.distantPast
    var passwords: [String: String] = [:]   // SSID -> password, this session only

    var autoLockOn: Bool {
        get { UserDefaults.standard.object(forKey: "autoLock") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoLock") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        Log.write("---- start " + (background ? "(login, background)" : "(manual)"))
        buildMenu()
        buildStatusItem()
        buildWindow()
        location.delegate = self
        if location.authorizationStatus == .notDetermined {
            location.requestWhenInUseAuthorization()
            location.startUpdatingLocation()   // some macOS versions only prompt once updates start
        }
        if background {
            NSApp.setActivationPolicy(.accessory)
        } else {
            NSApp.setActivationPolicy(.regular)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        startScan()
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow(); return true
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        m.stopUpdatingLocation()
        Log.write("Location permission: \(m.authorizationStatus.rawValue)")
        startScan()
    }

    // MARK: UI construction

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Hide Window", action: #selector(hideWindow), keyEquivalent: "w").target = self
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit WiFi AP Picker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = main
    }

    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateStatusIcon()
        let menu = NSMenu()
        menu.addItem(withTitle: "Show WiFi AP Picker", action: #selector(showWindow), keyEquivalent: "").target = self
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        statusItem.menu = menu
    }

    func updateStatusIcon() {
        let name = locked != nil ? "lock.fill" : "wifi"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "WiFi AP Picker")
        img?.isTemplate = true
        statusItem?.button?.image = img
        statusItem?.button?.toolTip = locked.map { "WiFi AP Picker - locked to \($0.bssid)" } ?? "WiFi AP Picker - not locked"
    }

    func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 560),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "WiFi AP Picker"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 820, height: 380)
        window.center()

        ssidPopup.target = self; ssidPopup.action = #selector(ssidChanged)
        scanButton.target = self; scanButton.action = #selector(scanClicked)
        let top = NSStackView(views: [NSTextField(labelWithString: "Network (SSID):"), ssidPopup, scanButton, currentLabel])
        top.spacing = 10

        let help = NSTextField(wrappingLabelWithString: "Green = recommended. Bold = connected now. Score = 60% signal + 40% free airtime (+5 for 5/6 GHz). Distance is a rough guess from signal. Double-click a row to connect.")
        help.textColor = .secondaryLabelColor
        help.font = NSFont.systemFont(ofSize: 11)

        let cols: [(String, String, CGFloat)] = [
            ("mark", "", 50), ("bssid", "Access point (BSSID)", 150), ("band", "Band", 65), ("ch", "Ch", 40),
            ("signal", "Signal", 55), ("rssi", "RSSI", 70), ("dist", "Est. distance", 90), ("clients", "Clients", 60),
            ("busy", "Channel busy", 110), ("aps", "APs on channel", 100), ("score", "Score", 55),
        ]
        for (id, title, w) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = w
            table.addTableColumn(c)
        }
        table.dataSource = self; table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.target = self; table.doubleAction = #selector(connectSelected)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScrollbar = true
        scroll.borderType = .bezelBorder
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)

        let connectBtn = NSButton(title: "Connect to selected", target: self, action: #selector(connectSelected))
        let bestBtn = NSButton(title: "Connect to best (top score)", target: self, action: #selector(connectBest))
        lockCheck.target = self; lockCheck.action = #selector(lockToggled)
        autoCheck.target = self; autoCheck.action = #selector(autoToggled)
        autoCheck.state = autoLockOn ? .on : .off
        loginCheck.target = self; loginCheck.action = #selector(loginToggled)
        loginCheck.state = Autostart.isOn ? .on : .off
        let row1 = NSStackView(views: [connectBtn, bestBtn, lockCheck, autoCheck, loginCheck])
        row1.spacing = 14

        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [top, help, scroll, row1, statusLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = window.contentView!
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            help.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            statusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
        ])
    }

    @objc func showWindow() {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func hideWindow() { window.close() }

    func windowWillClose(_ n: Notification) {
        // Keep running in the menu bar so the lock keeps working.
        NSApp.setActivationPolicy(.accessory)
    }

    func setStatus(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        statusLabel.stringValue = f.string(from: Date()) + "  " + s
        Log.write(s)
    }

    // MARK: Scanning

    @objc func scanClicked() { startScan() }

    /// quiet: routine background refresh, so don't touch the status line or the log.
    func startScan(quiet: Bool = false) {
        if scanning { return }
        scanning = true
        scanButton.isEnabled = false
        if !quiet { setStatus("Scanning...") }
        scanQueue.async { [weak self] in
            guard let self = self else { return }
            var result: [AP] = []
            var error: Error?
            do { result = try self.wifi.scan() } catch let e { error = e }
            DispatchQueue.main.async {
                self.scanning = false
                self.scanButton.isEnabled = true
                self.lastScan = Date()
                if let e = error {
                    self.setStatus("Scan failed: \(e.localizedDescription)")
                } else {
                    analyze(&result)
                    self.all = result
                    self.refreshSsids()
                    if result.isEmpty && self.wifi.hiddenBssids > 0 {
                        self.setStatus("macOS is hiding access point addresses. Allow Location for WiFi AP Picker in System Settings > Privacy & Security > Location Services, then scan again.")
                    } else if !quiet {
                        self.setStatus("Scan complete: \(result.count) access points.")
                    }
                    self.runStartupAutoLock()
                    self.checkAutoRelock()
                }
            }
        }
    }

    func refreshSsids() {
        let cur = wifi.currentSsid
        let prev = ssidPopup.titleOfSelectedItem
        var counts: [String: Int] = [:]
        for b in all where !b.ssid.isEmpty { counts[b.ssid, default: 0] += 1 }
        let ssids = counts.keys.sorted {
            if ($0 == cur) != ($1 == cur) { return $0 == cur }
            if counts[$0]! != counts[$1]! { return counts[$0]! > counts[$1]! }
            return $0 < $1
        }
        ssidPopup.removeAllItems()
        ssidPopup.addItems(withTitles: ssids)
        if let p = prev, ssids.contains(p) { ssidPopup.selectItem(withTitle: p) }
        else if let c = cur, ssids.contains(c) { ssidPopup.selectItem(withTitle: c) }
        render()
    }

    @objc func ssidChanged() { render() }

    func current() -> [AP] {
        let ssid = ssidPopup.titleOfSelectedItem ?? ""
        return all.filter { $0.ssid == ssid }
    }

    func render() {
        if let s = wifi.currentSsid, let b = wifi.currentBssid { currentLabel.stringValue = "Connected: \(s)  via  \(b)" }
        else { currentLabel.stringValue = wifi.currentSsid == nil ? "Not connected" : "Connected (address hidden: allow Location)" }
        rows = current().sorted { $0.score > $1.score }
        table.reloadData()
        updateStatusIcon()
    }

    // MARK: Table

    func numberOfRows(in t: NSTableView) -> Int { rows.count }

    func tableView(_ t: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        guard let col = col, row < rows.count else { return nil }
        let b = rows[row]
        let best = rows.first?.bssid == b.bssid
        let text: String
        switch col.identifier.rawValue {
        case "mark": text = locked?.bssid == b.bssid ? "LOCK" : (best ? "BEST" : "")
        case "bssid": text = b.bssid
        case "band": text = b.band
        case "ch": text = "\(b.channel)"
        case "signal": text = "\(b.signalPct)%"
        case "rssi": text = "\(b.rssi) dBm"
        case "dist": text = "~" + (b.distM < 10 ? String(format: "%.1f", b.distM) : String(format: "%.0f", b.distM)) + " m"
        case "clients": text = b.stations >= 0 ? "\(b.stations)" : "n/a"
        case "busy": text = b.loadMeasured ? "\(b.utilPct)%" : "~\(b.loadPct)% (est.)"
        case "aps": text = "\(b.apsNearChannel)"
        default: text = String(format: "%.0f", b.score)
        }
        let f = NSTextField(labelWithString: text)
        f.lineBreakMode = .byTruncatingTail
        let connected = wifi.currentBssid == b.bssid
        f.font = connected ? NSFont.boldSystemFont(ofSize: 12) : NSFont.systemFont(ofSize: 12)
        if best { f.textColor = .systemGreen }
        return f
    }

    // MARK: Connecting and locking

    @objc func connectSelected() {
        let r = table.selectedRow
        guard r >= 0, r < rows.count else { setStatus("Select an access point first."); return }
        connect(rows[r], userAction: true)
    }

    @objc func connectBest() {
        guard let best = current().max(by: { $0.score < $1.score }) else { setStatus("No access points for this network."); return }
        connect(best, userAction: true)
    }

    func password(for ap: AP, ask: Bool) -> String?? {
        if wifi.isOpen(ap) { return .some(nil) }
        if let p = passwords[ap.ssid] { return .some(p) }
        if let p = wifi.keychainPassword(for: ap) { passwords[ap.ssid] = p; return .some(p) }
        guard ask else { return nil }
        let alert = NSAlert()
        alert.messageText = "Password for \"\(ap.ssid)\""
        alert.informativeText = "macOS needs the Wi-Fi password to join a specific access point. It is kept in memory only until the app quits."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Connect"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        passwords[ap.ssid] = field.stringValue
        return .some(field.stringValue)
    }

    func connect(_ ap: AP, userAction: Bool) {
        guard let pw = password(for: ap, ask: userAction || !background) else {
            setStatus("Need the Wi-Fi password for \(ap.ssid) to switch access points.")
            return
        }
        if userAction && lockCheck.state == .on { locked = ap }
        lastLockAttempt = Date()
        setStatus("Connecting to \(ap.bssid) (\(ap.band), ch \(ap.channel))...")
        scanQueue.async { [weak self] in
            var err: Error?
            do { try self?.wifi.associate(ap, password: pw) } catch let e { err = e }
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let e = err { self.setStatus("Connect failed: \(e.localizedDescription)") }
                else { self.setStatus("Connected to \(ap.bssid).") }
                self.render()
            }
        }
    }

    @objc func lockToggled() {
        if lockCheck.state == .off {
            locked = nil
            setStatus("Lock off. macOS will roam on its own again.")
            render(); return
        }
        var target: AP?
        if table.selectedRow >= 0 && table.selectedRow < rows.count { target = rows[table.selectedRow] }
        if target == nil, let cb = wifi.currentBssid { target = all.first { $0.bssid == cb } }
        guard let t = target else { lockCheck.state = .off; setStatus("Select an access point to lock to."); return }
        lockTo(t, "Locked to ")
    }

    func lockTo(_ t: AP, _ msg: String) {
        locked = t
        lockReconnects = 0
        lockCheck.state = .on
        if wifi.currentBssid != t.bssid { connect(t, userAction: false) }
        setStatus(msg + "\(t.bssid) (\(t.band), ch \(t.channel), score \(Int(t.score))). Closing the window keeps it running in the menu bar.")
        render()
    }

    @objc func autoToggled() {
        autoLockOn = autoCheck.state == .on
        if autoLockOn && locked == nil { autoLock("Auto-locked to ") }
    }

    @objc func loginToggled() {
        do {
            try Autostart.set(loginCheck.state == .on)
            setStatus(loginCheck.state == .on ? "Will start at login, in the menu bar." : "Won't start at login.")
        } catch {
            setStatus("Couldn't change login setting: \(error.localizedDescription)")
            loginCheck.state = Autostart.isOn ? .on : .off
        }
    }

    func runStartupAutoLock() {
        guard autoLockPending else { return }
        autoLockPending = false
        if autoLockOn && locked == nil { autoLock("Auto-locked to ") }
    }

    // Lock to the best AP on the network you're on; stay on the current AP unless the best is 5+ points better.
    func autoLock(_ msg: String) {
        guard let ssid = wifi.currentSsid else { setStatus("Auto-lock waiting: not connected to Wi-Fi."); autoLockPending = true; return }
        let cands = all.filter { $0.ssid == ssid }
        guard let best = cands.max(by: { $0.score < $1.score }) else { return }
        if ssidPopup.titleOfSelectedItem != ssid { ssidPopup.selectItem(withTitle: ssid) }
        let mine = cands.first { $0.bssid == wifi.currentBssid }
        let target = (mine != nil && best.score - mine!.score < 5) ? mine! : best
        lockTo(target, msg)
    }

    // In auto mode: if the locked AP faded (you moved) and another is much better, move the lock.
    func checkAutoRelock() {
        guard autoLockOn, let l = locked else { return }
        let cands = all.filter { $0.ssid == l.ssid }
        guard let best = cands.max(by: { $0.score < $1.score }) else { return }
        let now = cands.first { $0.bssid == l.bssid }
        let faded = now == nil || now!.rssi < -75
        if faded && best.bssid != l.bssid && best.score - (now?.score ?? 0) >= 15 {
            lockTo(best, "Signal from old AP got weak, moved lock to ")
        } else if let n = now {
            locked = n   // keep the freshest CWNetwork for reconnecting
        }
    }

    func tick() {
        if autoLockPending && Date().timeIntervalSince(lastScan) > 10 { startScan(quiet: true) }
        if let l = locked {
            let onIt = wifi.currentBssid == l.bssid
            if !onIt && Date().timeIntervalSince(lastLockAttempt) > 15 {
                lockReconnects += 1
                let from = wifi.currentBssid ?? "disconnected"
                setStatus("macOS switched to \(from); pulling back to \(l.bssid) (re-locks so far: \(lockReconnects))")
                connect(l, userAction: false)
            }
        }
        // Rescan periodically: often while the window is open, rarely in the background (scans briefly slow Wi-Fi).
        let every: TimeInterval = window.isVisible ? 30 : 120
        if Date().timeIntervalSince(lastScan) > every { startScan(quiet: true) } else if window.isVisible { render() }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
