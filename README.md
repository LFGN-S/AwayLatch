# AwayLatch

AwayLatch locks your Mac when a monitored Bluetooth Low Energy device moves away. It runs in the menu bar and works with devices such as an Apple Watch or iPhone.

[简体中文](README.zh-cn.md)

## Install

You need a Mac with Bluetooth Low Energy support and macOS 15.6 or later.

1. Download `AwayLatch-macOS.zip` from [GitHub Releases](https://github.com/LFGN-S/AwayLatch/releases).
2. Unzip it, move `AwayLatch.app` to Applications, and double-click the app.

### Gatekeeper on first launch

The app uses ad hoc signing and hasn’t been notarized by Apple. On first launch, macOS may say that the developer can’t be verified or that Apple can’t check the app for malicious software.

If you’re sure the ZIP came from this project’s GitHub Releases and hasn’t been modified, dismiss the alert and go to **System Settings → Privacy & Security**. Under **Security**, click **Open Anyway**, authenticate if prompted, and confirm that you want to open the app. The button is available for about an hour after you try to open the app. macOS saves the exception for this app. [Apple Support](https://support.apple.com/en-us/102445)

## Using AwayLatch

Allow Bluetooth access on first launch. Notification access lets AwayLatch report which device triggered a lock.

Open **Devices to Monitor** in the menu bar and select one or more nearby devices. The menu shows devices macOS reports as paired by default. Turn on **Include Other Nearby Devices** to find additional devices. Selected devices stay at the top of the list when their signal is missing.

“Name match” means one nearby device shares a name with one entry in the paired list. This is a hint. AwayLatch stores your selection by Bluetooth UUID. If several devices share a name, turn on **Include Other Nearby Devices** and use the short IDs to tell them apart.

Menus follow the preferred languages in macOS, with English as the fallback.

## Build from source

The project was tested with Xcode 27.2 and 27.3.

1. Clone the repository and open the project.

   ```sh
   git clone https://github.com/LFGN-S/AwayLatch.git
   cd AwayLatch
   open AwayLatch.xcodeproj
   ```

2. Select the **AwayLatch** scheme and **My Mac**, then choose **Product → Run**.

## How locking works

Each device is monitored independently. Once AwayLatch has detected a selected device nearby, that device can trigger a lock when its signal stays weak or goes missing.

For nearby devices monitored through Bluetooth advertisements, AwayLatch opens a scan every quarter of the departure confirmation time. Each scan ends as soon as all those devices have a qualifying reading. A full window with no qualifying reading counts as one failure for that device. AwayLatch estimates the window from successive broadcasts during continuous scanning. The wait for the first broadcast is excluded.

After three consecutive failures for the same device, AwayLatch scans continuously through the deadline. The deadline is measured from the **start of the first failed scan**. A qualifying reading resets that device’s confirmation. With a 120-second setting, the three sampled scans start 30 seconds apart.

AwayLatch uses continuous monitoring when the setting is too short to fit the sampled scans and final check. Monitoring pauses while the Mac is locked, asleep, or automatic locking is disabled. Opening the device submenu starts continuous discovery.

If the screen saver fails to start or macOS hasn’t confirmed the lock after about two seconds, AwayLatch waits one second and checks again. It retries once if the screen is still unlocked and a device that triggered the request is still away and monitored. Simultaneous departures share one request. AwayLatch sends one notification after macOS confirms the lock.

## Settings

| Option | What it controls |
| --- | --- |
| Lock Threshold (RSSI) | Defaults to −70 dBm. Options range from −45 to −90 dBm in 5 dBm steps. Choose **Disable Automatic Locking** to pause departure locking. |
| Departure Confirmation Time | Presets from 10 to 600 seconds. Continuous-only monitoring starts the timer when a weak or missing signal is detected. |
| Lock with Screen Saver | Starts the screen saver. The macOS Lock Screen settings control when a password is required. |
| Open at Login | Starts AwayLatch when you log in. |

## Upgrading from BLELock

Quit and remove BLELock before opening AwayLatch. AwayLatch imports selected devices and lock settings on first launch. macOS may ask for Bluetooth and notification access again.

## Package a release

Run these commands from the repository root. The Release configuration uses the project’s ad hoc signing and builds a universal app for Apple silicon and Intel Macs.

```sh
xcodebuild -project AwayLatch.xcodeproj -scheme AwayLatch \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath build/DerivedData 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO build &&
ditto -c -k --norsrc --qtn --keepParent \
  build/DerivedData/Build/Products/Release/AwayLatch.app build/AwayLatch-macOS.zip
```

Upload `build/AwayLatch-macOS.zip` as a GitHub Release asset.

## Credits and license

AwayLatch is based on BLELock by Shawn Rain, which was based on BLEUnlock by Takeshi Sone. [BLELock](https://github.com/ShawnRn/BLELock) · [BLEUnlock](https://github.com/ts1/BLEUnlock)

Licensed under the MIT License. [LICENSE](LICENSE)
