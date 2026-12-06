Pick one Wi-Fi access point out of many that share a network name, and stay on it.

| File | For |
|---|---|
| `WiFi-AP-Picker-Setup.exe` | Windows 10/11 installer. No admin needed. Adds a Start menu shortcut and an uninstaller. |
| `WiFi-AP-Picker-Windows.exe` | Windows 10/11, the same app as one portable file. Nothing to install. |
| `WiFi-AP-Picker-macOS.zip` | macOS 11+, Apple Silicon and Intel. Not notarized: right-click > Open the first time. |
| `WiFi-AP-Picker-Linux-x86_64` | Linux with NetworkManager, glibc 2.35+. `chmod +x` and run. |
| `wifi_ap_picker.py` | Linux source version for older distros. Needs Python 3.8+ and tkinter. |

Setup notes for each platform are in the [README](https://github.com/Sarthak90210/wifi-ap-picker#download).

The macOS build compiles in CI but hasn't been run on a Mac yet. The Linux build was tested against a fake NetworkManager, not real Wi-Fi hardware. Please open an issue if something doesn't work.
