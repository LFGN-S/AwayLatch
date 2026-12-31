<img align="right" width="84" height="84" alt="" src="AwayLatch/Images.xcassets/AppIcon.appiconset/default.png">

# AwayLatch

[简体中文](README.zh-cn.md) · [Build from source](#build-from-source) · [Tune the settings](#tune-the-settings) · [Design principles](#design-principles)

AwayLatch runs in the macOS menu bar. Choose a Bluetooth Low Energy (BLE) device you carry, such as an Apple Watch or iPhone. Once AwayLatch detects it nearby, a sustained drop or loss of signal triggers a screen lock request. **AwayLatch never unlocks your Mac.**

**3.1.0** · macOS 15.6 or later · Apple silicon and Intel · [MIT license](LICENSE)

## First run

1. **Allow Bluetooth access.** If you previously declined, choose “Allow Bluetooth Access…” at the top of the menu. Notifications are optional. Enable them to see which device triggered a confirmed lock.
2. **Start with one device.** Open “Devices” and select something you take with you. The menu lists paired devices by default. “Include Other Nearby Devices” expands the list without changing your selection. If names match, check the short IDs before selecting.
3. **Wait for “Monitoring” at your desk.** Start with **−70 dBm and 10 seconds**. Walk away with the device, then check “Lock History” when you return to see what triggered the request and whether macOS locked the screen.

**Any ready device can trigger a lock.** “Monitoring (1/2)” means one of two selected devices is ready. Walking away with a ready watch can lock your Mac even if your phone stays on the desk.

Selected devices stay at the top and can be deselected while offline. Deselect all devices to stop background monitoring. Quitting requires Touch ID or a password. If authentication is unavailable, the app stays open. Shutdown and restart are exempt.

## Tune the settings

| Menu item | Default | Presets | Custom range (whole numbers) |
| --- | ---: | --- | --- |
| Lock Threshold | −70 dBm | −60, −65, −70, −75, −80 | −100 to −45 dBm |
| Confirmation | 10 s | 10, 60, 120, 180, 300 | 10 to 1200 s |

**A threshold closer to zero requires a stronger signal.** At −70 dBm, both −68 and −70 qualify. A reading of −74 falls short. Watch the readings where you usually sit and adjust one setting at a time.

| What you notice | What to try first |
| --- | --- |
| “Away” locks while you’re at your desk | Lower the threshold from −70 to −75 dBm to allow a weaker signal. |
| Brief signal gaps cause “Lost” locks | Increase the confirmation time. This also delays locking when you leave. |
| The signal often qualifies after you walk away | Try −65 dBm, then make sure the device still becomes ready at your desk. |
| A device stays on “Waiting” or “Waiting for reading” | Check Bluetooth access and the device row for readings. Even a connected device needs a qualifying reading to become ready. |

Choose “Custom…” at the bottom of either submenu. The threshold field includes the minus sign. Type `68` or paste `−68` for −68 dBm. ↑ and ↓ adjust the signed value by one. Press Return to save or Esc to cancel. Entering a preset value selects that preset. Monitoring stays active at −100 dBm.

Monitoring continues while you edit. During departure confirmation or a pending lock request, **the main menu shows the active values and the submenus mark the saved values**. The latest settings take effect when the current checks finish. After a threshold change, each device must qualify again.

- **Lock with Screen Saver** is off by default. AwayLatch requests a lock directly after confirming departure. Turn this on to start the screen saver instead. The [macOS Lock Screen settings](https://support.apple.com/guide/mac-help/mh11784/mac) determine when a password is required.
- **Open at Login** reflects the system registration. If approval is pending, select it to open System Settings.

## Design principles

1. **Establish presence before detecting departure.** Selections are saved by Bluetooth UUID. After a restart, wake or unlock, each device needs a fresh qualifying reading. A device that stays absent cannot repeatedly trigger locks.
2. **Use one threshold for readiness and recovery.** During continuous monitoring, AwayLatch smooths up to five recent readings. A weak signal or a sustained gap starts confirmation. Switching between the two keeps the original timer. One valid reading at or above the threshold cancels that device’s timer and starts a new average.
3. **Track devices independently and combine simultaneous departures.** One device’s recovery leaves the others’ timers intact. The menu shows the earliest visible countdown after a short delay (2 seconds at the default, 5 seconds otherwise). The last 5 seconds appear beside the menu bar icon.
4. **Scan only when needed.** The 10-second setting listens continuously. Longer settings allow sampling when signals are stable. Background monitoring pauses during screen lock, sleep and inactive sessions. The menu reuses existing readings.
5. **Verify the outcome with macOS.** Bluetooth readings tell AwayLatch when to request a lock. Starting the screen saver alone cannot confirm a lock. Only a confirmed lock produces a success notification.

### Why did the countdown disappear?

In a simulation of 3.1.0, we set the threshold to −70 dBm and confirmation to 10 seconds. The device qualified at second 0 with −70 dBm. It then reported −74 dBm every second except at second 10.

| Reading at second 10 | Effect on confirmation | Departure detected |
| --- | --- | --- |
| −71 dBm | The timer keeps running from second 1 | Second 11 |
| −70 dBm | The timer is cancelled and starts again at second 11 | Second 21 |

The table shows when AwayLatch detected a departure. **A 10-second setting does not guarantee a locked screen 10 seconds after you leave.** Repeated qualifying readings near the threshold can postpone a lock indefinitely. To lock immediately, press [Control–Command–Q](https://support.apple.com/en-us/102650).

<details>
<summary>How does sampling affect timing?</summary>

When conditions allow, scans start a quarter of the confirmation time apart. A 90-second setting gives a 22.5-second interval. It can take up to another interval to reach the first missed scan. A brief return between scans can go undetected.

Only a ready device can accumulate misses. A miss requires a full window without a qualifying reading. AwayLatch counts from the start of that device’s first missed scan. After three consecutive misses, continuous listening resumes for at least two windows. A scan can end early once every device monitored by advertisement qualifies. Scanning is continuous during initial discovery, while “Devices” is open or when the windows are too long for sampling.

</details>

## Read the lock history

“Lock History” groups up to 10 automatic lock results from the last 14 days by date. **Check the lock result first, then the reason for each device.**

| Field | Meaning |
| --- | --- |
| Confirmed / Unconfirmed | Whether AwayLatch observed a locked session within the time allowed. For “Unconfirmed”, check the Mac’s actual state and, if using the screen saver, the password delay. |
| Retried | A second attempt was made and the lock was confirmed. |
| Away | There was a recent reading when the device was judged to have left, but the signal had yet to recover. Signal strength cannot tell you the exact distance. |
| Lost | No valid reading arrived in the final observation window. The signal may have disappeared partway through confirmation. |

Select an entry for the lock method, last raw and smoothed signal strength (RSSI), reading source and age, threshold, configured and elapsed confirmation times, and missed scan windows. The timestamp marks the outcome. The signal snapshot captures the earlier departure decision.

AwayLatch retries at most once. It allows up to 10 seconds for macOS to confirm a direct lock or 65 seconds when using the screen saver. These limits are separate from your Bluetooth confirmation setting.

### Local data and privacy

“Show Logs in Finder” opens `~/Library/Application Support/AwayLatch/Logs/`. AwayLatch does not upload these files.

- `locks-v3.jsonl` contains lock results, device labels and signal snapshots. Redact names before sharing records or screenshots.
- Daily `YYYY-MM-DD.log` diagnostics use short identifiers that change between launches. They omit device names and full identifiers.
- Both roll off after 14 days. Cleanup runs at launch, on session restoration and periodically during monitoring. Device selections and names live separately in local preferences. macOS manages its own unified log.

## Build from source

This repository distributes source only. You’ll need a Mac with BLE support and Xcode. Version 3.1.0 was built with Xcode 27.3 using ad hoc signing. Apple has not notarized the app. Direct locking uses a private macOS interface that may change in a system update.

Clone the [repository](https://github.com/LFGN-S/AwayLatch) or choose “Code” → “Download ZIP” and extract it. Run this command from the project root to build a universal app.

```sh
xcodebuild -project AwayLatch.xcodeproj -scheme AwayLatch \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath build/DerivedData 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO build
```

Quit any running copy, move `build/DerivedData/Build/Products/Release/AwayLatch.app` to Applications and open it. For development, open `AwayLatch.xcodeproj`, select the “AwayLatch” scheme and “My Mac”, then choose “Product” → “Run”. The [maintainer guide](AGENTS.md) covers implementation details and regression checks in Chinese.

## Credits and license

AwayLatch builds on [BLELock](https://github.com/ShawnRn/BLELock) by Shawn Rain, which builds on [BLEUnlock](https://github.com/ts1/BLEUnlock) by Takeshi Sone. AwayLatch is available under the [MIT license](LICENSE).
