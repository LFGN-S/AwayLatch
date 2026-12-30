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

Version 2.3.2 was built with Xcode 27.3. Quit any running copy of AwayLatch before testing another build.

1. Clone the repository and open the project.

   ```sh
   git clone https://github.com/LFGN-S/AwayLatch.git
   cd AwayLatch
   open AwayLatch.xcodeproj
   ```

2. Select the **AwayLatch** scheme and **My Mac**, then choose **Product → Run**.

## Settings

| Option | Behavior |
| --- | --- |
| Lock Threshold (RSSI) | Choose −60, −65, −70, −75, or −80 dBm. The default is −70 dBm. Values closer to zero require a stronger signal. The same menu includes **Disable Automatic Locking**. |
| Departure Confirmation Time | Choose 10, 60, 120, 180, or 300 seconds. The default 10-second setting uses continuous scanning. Longer settings use sampled scans when possible. |
| Lock with Screen Saver | Starts the screen saver. The macOS Lock Screen settings control when a password is required. Leave this off to request an immediate lock. |
| Open at Login | Reflects the system’s registration status. If approval is pending, choose this item to open System Settings. |
| Lock History | Review the last 14 days of automatic lock results or open the log folder in Finder. |

Upgrades preserve selected devices, supported settings, and the disabled state. Other numeric settings move to the closest preset. Ties use the shorter time. For example, 90 seconds becomes 60, and 600 becomes 300.

## Design

### Device identity and signal sources

[LEDeviceInfo.swift](AwayLatch/LEDeviceInfo.swift) uses system addresses in memory to remove duplicate pairing rows while keeping separate devices with the same name. [BLE.swift](AwayLatch/BLE.swift) merges advertisements and peripherals already connected to macOS by Core Bluetooth UUID, querying Device Information, Battery, and Human Interface services. Pairing addresses only deduplicate the system list. Monitoring always follows the selected UUID.

Some mice stop advertising once connected. “Connected” describes the system link. A device needs a valid signal measurement to become ready. AwayLatch requests its own connection only for eligible peripherals the user selects. It reads connected RSSI every 2 seconds, allows 4.5 seconds before treating the signal as missing, and falls back to advertisements when reads time out. A paired row without a usable BLE identifier remains unavailable for selection.

### Independent departure detection

1. **Waiting for proximity.** At startup, after unlocking or waking, and on return, a single valid reading at or above the selected threshold makes a device ready. Both −70 and −62 dBm qualify at −70 dBm. Selecting a device alone never locks the Mac.
2. **Ready.** AwayLatch smooths up to five recent readings and discards stale samples after a long gap. Under continuous monitoring, weak and missing signals share a confirmation period. Alternating between them cannot postpone the deadline indefinitely.
3. **Recovery or departure.** A qualifying signal clears only that device’s pending departure. Any ready device can trigger a lock. Simultaneous departures share one request. Unlocking preserves all selections and resets readiness for each device. A device that remains absent cannot repeatedly trigger a lock.

If A leaves and triggers a lock, B can trigger the next lock as soon as B qualifies after unlocking. When A returns and qualifies, both devices can independently trigger another lock.

### Scanning and power

When nearby signals are stable, each round starts a quarter of the confirmation time after the previous one. A 120-second setting gives 30-second intervals. Window estimates use advertisement gaps during continuous listening, excluding the wait for the first packet. An unusually long gap needs corroboration before it changes the estimate. A round may end early once every advertisement target qualifies. Devices that have yet to qualify share these windows for rediscovery. A brief return between windows may go undetected.

Only ready devices accumulate misses. A full window without a qualifying reading counts as one miss. After three consecutive misses, continuous listening resumes. The deadline runs from the **start of the first missed round** for that device, with at least two windows of uninterrupted listening at the end. Sampled checks and their final confirmation accept a single strong reading of at least −60 dBm or a qualifying average of at least two readings. Initial readiness always uses the selected threshold.

Continuous scanning is used during initial discovery, when the windows cannot fit, and while the device submenu is open. Scanning stops if all targets supply active readings. Menu rows use snapshots and request no extra scans for display updates. Locking, sleeping, switching away from the session, and disabling automatic locking pause background monitoring. The user can still open the device submenu for discovery while automatic locking is disabled.

### System confirmation and local records

[AppDelegate.swift](AwayLatch/AppDelegate.swift) coordinates monitoring, lock requests, and the menu. It distinguishes starting the screen saver from confirming a lock. If startup fails or the lock is unconfirmed after about 2 seconds, it rechecks 1 second later and retries at most once. It avoids restarting a running saver. Returning devices cancel their pending departures, and stopping monitoring cancels the request. A late system confirmation can arrive within 10 seconds for direct locks or 65 seconds for the screen saver. The app sends one success notification only after confirmation. “Lock Not Confirmed” means the deadline passed without confirmation.

[ActivityLog.swift](AwayLatch/ActivityLog.swift) keeps local files in `AwayLatch/Logs` under the user’s Application Support directory. Diagnostic events use short per-process device identifiers. Lock history includes time, device labels, reason, result, and retry status. Both roll off after 14 days. Cleanup runs at launch, on wake, and when reading history. During monitoring it also uses the existing watchdog about once an hour. Expired records left while the app is closed are removed at next launch. AwayLatch does not upload these files. macOS manages its own unified log separately.

Launching a duplicate leaves the existing instance in control. Quitting requires owner authentication, with an exception for shutdown and restart.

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
