# WiFi AP Picker

<img src="icons/app-256.png" width="96" align="right" alt="">

Big Wi-Fi networks, like a campus or an office, often run dozens of routers under one network name. If they aren't a proper mesh, your laptop keeps hopping between them. Each hop drops your connection for a second or two, and sometimes it lands on a router at the other end of the corridor.

I wrote this to stop that. It lists every access point broadcasting your network name, scores each one on how close and how busy it is, and keeps your laptop on the one you pick. It runs on Windows, macOS and Linux.

![Linux version, locked to the best access point (test data)](docs/linux.png)

## What it does

- Scans and lists every access point (BSSID) for a network name, with band, channel, signal, RSSI, an estimated distance, client count and how busy the channel is.
- Gives each access point a score: 60% signal, 40% free airtime, plus 5 points for 5 or 6 GHz. The highest score is marked BEST.
- Connects you to a specific access point. Double-click a row, or use "Connect to best".
- Locks you to that access point. Every 5 seconds it checks which one you're on, and if the OS has roamed you elsewhere, it pulls you back.
- Auto-lock (on by default) picks the best access point at startup. If you walk away and its signal drops below -75 dBm while another one scores 15+ points higher, the lock moves over.
- Can start at login, hidden in the tray or menu bar, so the lock is always on.
- Writes a log, so you can see what happened if something goes wrong.

Traffic numbers come from the BSS Load element that many enterprise access points (Cisco, Aruba and others) put in their beacons: connected clients and channel utilization. Access points that don't send it get an estimate from how many other access points share or overlap their channel, and the table marks those "(est.)". No app can see how much data other people are actually moving through a router you don't manage.

The distance is a rough guess from signal strength. Walls and bodies throw it off.

## Download

Grab the file for your OS from the [latest release](https://github.com/Sarthak90210/wifi-ap-picker/releases/latest).

### Windows 10/11

Download `WiFi-AP-Picker-Setup.exe` and run it. It installs into your user folder without admin rights and adds a Start menu shortcut, so you can find it by searching "WiFi AP Picker". During setup you can choose to start it with Windows and add a desktop shortcut. To remove it, go to Settings > Apps > Installed apps.

If you'd rather not install anything, `WiFi-AP-Picker-Windows.exe` is the same app as a single file. Put it anywhere and run it. Both use the .NET Framework 4 that ships with Windows.

Neither file is code-signed, so SmartScreen may warn you the first time. Click "More info", then "Run anyway".

Windows-only extras:

- Minimizing while locked sends it to the tray. The tray icon gets a green padlock badge when locked.
- "Start with Windows" adds a per-user startup entry that launches it hidden in the tray.
- Two buttons set the Wi-Fi driver's "Roaming Aggressiveness" to Lowest or back to Medium. That makes Windows less eager to roam in the first place. It asks for admin and the Wi-Fi drops for a few seconds. Intel adapters have this setting. Some other brands call it something else.
- Log: `%APPDATA%\WifiPicker\log.txt`

### macOS 11 or later

Download `WiFi-AP-Picker-macOS.zip`, unzip it and drag "WiFi AP Picker" to Applications. It's a universal app for Apple Silicon and Intel.

It isn't notarized (that needs a paid Apple developer account), so the first launch gets blocked. Either right-click the app, choose Open, then Open again, or run:

```bash
xattr -dr com.apple.quarantine "/Applications/WiFi AP Picker.app"
```

Allow Location access when it asks. macOS hides access point addresses from apps without it, and without them the app can't tell the access points apart. The app never reads or stores your location. If you said no, turn it on later in System Settings > Privacy & Security > Location Services.

For password-protected networks, macOS needs the password to join a specific access point. The app tries the keychain first, which may show a keychain prompt, then asks you. It keeps the password in memory only.

Closing the window keeps it running in the menu bar. The icon is a padlock while locked. "Start at login" installs a LaunchAgent in `~/Library/LaunchAgents`. Log: `~/Library/Logs/WiFiAPPicker.log`

### Linux (NetworkManager)

Download `WiFi-AP-Picker-Linux-x86_64`, then:

```bash
chmod +x WiFi-AP-Picker-Linux-x86_64
./WiFi-AP-Picker-Linux-x86_64 --install   # optional: adds it to your applications menu
./WiFi-AP-Picker-Linux-x86_64
```

It talks to NetworkManager through `nmcli`, so it works on most desktop distros (Ubuntu, Fedora, Mint, Arch with NetworkManager). If `iw` is installed it also reads exact signal levels and the BSS Load element. Without `iw` the signal comes from NetworkManager's percentage and the load is always estimated.

The binary needs glibc 2.35 or newer. On anything older, or if you'd rather run the source, use `wifi_ap_picker.py` from the release with Python 3.8+ and tkinter (`sudo apt install python3-tk` on Debian and Ubuntu).

Closing the window while locked keeps it running in the background. Launch it again to bring the window back, or use the Quit button to exit for real. "Start at login" adds `~/.config/autostart/wifi-ap-picker.desktop`, which starts it hidden. Log: `~/.local/state/wifi-ap-picker/log.txt`

You need a saved connection for the network first. Connect once from your normal Wi-Fi menu.

## How the lock works

None of these operating systems has a simple "stay on this access point" switch, so each version does it a little differently:

| | Connect to one access point | Keep you there |
|---|---|---|
| Windows | `WlanConnect` with a one-entry BSSID list | Re-connect when the BSSID changes, plus optional lower roaming aggressiveness |
| macOS | `CWInterface.associate(to:password:)` with the scanned network object | Re-associate when the BSSID changes |
| Linux | `nmcli connection up id <name> ap <BSSID>` | Re-connect when the BSSID changes |

A pull-back costs a second or two of connectivity, about the same as the roam it undoes. If your laptop gets pulled back over and over, the access point you locked to is probably too far away. Turn on auto-lock or pick a closer one.

## Building from source

Windows, in PowerShell. Uses the C# compiler built into Windows, so no Visual Studio needed:

```powershell
powershell -ExecutionPolicy Bypass -File windows\build.ps1
```

The installer is built from `windows\installer.iss` with [Inno Setup 6](https://jrsoftware.org/isinfo.php): `ISCC.exe /DAppVersion=1.0.0 windows\installer.iss`.

macOS, with the Xcode command line tools:

```bash
bash macos/build.sh 1.0.0
```

Linux:

```bash
python3 -m unittest discover -s linux/tests
python3 linux/wifi_ap_picker.py
```

`linux/tests/fake-bin/nmcli` is a fake NetworkManager with a few made-up access points. Put it first on your `PATH` to try the Linux app on a machine without Wi-Fi, such as WSL. Write a different BSSID to `$FAKE_NM_STATE` to fake a roam.

The icons are drawn in code by `windows/make-icons.ps1`. GitHub Actions builds all three versions on every push and publishes a release for every `v*` tag.

## Status

I use the Windows version daily, and I tested its scanning, lock, pull-back and startup on a real campus network. I tested the Linux version against the fake NetworkManager above, not on real Wi-Fi hardware yet. The macOS version builds in CI but I haven't run it on a Mac. Bug reports from either are welcome.

## License

MIT
