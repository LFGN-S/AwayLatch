# AwayLatch

AwayLatch locks your Mac when a monitored Bluetooth Low Energy device moves away. It runs in the menu bar and works with devices such as an Apple Watch or iPhone.

[简体中文](README.zh-cn.md)

## Install from source

This repository distributes source code only. AwayLatch 3.1.0 was built with Xcode 27.3. You need a Mac with Bluetooth Low Energy support running macOS 15.6 or later.

1. Clone the repository or choose **Code → Download ZIP** on GitHub and extract the source.
2. Run the command below from the project root to build a universal app for Apple silicon and Intel Macs.
3. Quit any running copy of AwayLatch. Move `build/DerivedData/Build/Products/Release/AwayLatch.app` to Applications and open it.

```sh
xcodebuild -project AwayLatch.xcodeproj -scheme AwayLatch \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath build/DerivedData 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO build
```

The project uses ad hoc signing and has not been notarized by Apple. For development, open `AwayLatch.xcodeproj`, select the **AwayLatch** scheme and **My Mac**, and choose **Product → Run**.

## Using AwayLatch

Allow Bluetooth access on first launch. If you previously denied access, choose **Allow Bluetooth Access…** at the top of the menu or open **System Settings → Privacy & Security → Bluetooth**. Allow notifications to see which device triggered a lock.

Open **Devices** and select one or more nearby devices. The menu shows devices macOS reports as paired by default. Turn on **Include Other Nearby Devices** to find additional devices. Selected devices stay at the top and can be deselected even when offline.

- A dot and a text label show the current status. With one device selected, the header shows its name and a signal snapshot when available. The main menu also shows the current threshold and confirmation time.
- “Monitoring” means the single selected device is ready. “Monitoring (1/2)” means one of two selected devices is ready. Any ready device can independently trigger a lock.
- Rows show signal strength when available, for example “Watch · −56 dBm”. A selected device that has yet to qualify shows “Waiting” or, when connected without a reading, “Waiting for reading”. Rows update in place when a reading appears or expires or readiness changes.
- Hover over a unique name match for a hint about the paired entry. Names are only a guide. AwayLatch saves your selection by Bluetooth UUID. If several devices share a name, turn on **Include Other Nearby Devices** and use the short IDs to tell them apart.

Menus follow the preferred languages in macOS, with English as the fallback.

## Settings

| Option | Behavior |
| --- | --- |
| Lock Threshold | Choose −60, −65, −70, −75, or −80 dBm, or enter a whole number from −100 to −45 dBm. The default is −70 dBm. Values closer to zero require a stronger signal. |
| Confirmation | Choose 10, 60, 120, 180, or 300 seconds, or enter 10 to 1200 whole seconds. The default of 10 seconds uses continuous scanning. Longer settings use sampled scans when possible. |
| Lock with Screen Saver | Starts the screen saver. The macOS Lock Screen settings control when a password is required. Leave this off to request an immediate lock. |
| Open at Login | Reflects the system’s registration status. If approval is pending, choose this item to open System Settings. |
| Lock History | See up to 10 recent automatic lock results from the last 14 days, grouped by date. Select a row for details or use “Show Logs in Finder” at the bottom for the full history. |

Choose “Custom…” at the bottom of either submenu. The threshold field already shows the minus sign. Type 68 or paste −68 for −68 dBm. Up and Down adjust the signed value by one. Press Return to save or Esc to cancel. Invalid input shows the allowed range. Entering a preset value selects that preset. Monitoring remains active at −100 dBm.

Editing leaves monitoring active. Changing the threshold requires devices to qualify again. If a departure or system lock request is in progress, it keeps its original settings until the round ends. The main menu shows the active values and the submenus mark your latest saved choices. Valid custom values persist across launches.

## Design

### Device identity and signal sources

[LEDeviceInfo.swift](AwayLatch/LEDeviceInfo.swift) uses system addresses in memory to remove duplicate pairing rows while keeping separate devices with the same name. [BLE.swift](AwayLatch/BLE.swift) merges advertisements and peripherals already connected to macOS by Core Bluetooth UUID, querying Device Information, Battery, and Human Interface services. Pairing addresses only deduplicate the system list. Monitoring always follows the selected UUID.

Some mice stop advertising once connected. “Connected” describes the system link. A device needs a valid signal measurement to become ready. AwayLatch requests its own connection only for eligible peripherals the user selects. It reads connected RSSI every 2 seconds, allows 4.5 seconds before treating the signal as missing, and falls back to advertisements when reads time out. A paired row without a usable BLE identifier remains unavailable for selection.

After a brief disconnection or when departure confirmation begins, AwayLatch rechecks system connections. If an eligible accessory has reconnected to macOS, AwayLatch can make up to two early attempts to restore its local connection during cooldown. Attempts are at least 6 seconds apart. Reconnecting preserves the departure deadline. Only a qualifying signal cancels confirmation.

### Independent departure detection

1. **Waiting for proximity.** At startup, after unlocking or waking, and on return, a single valid reading at or above the selected threshold makes a device ready. Both −70 and −62 dBm qualify at −70 dBm. Selecting a device alone never locks the Mac.
2. **Ready.** Under continuous monitoring, AwayLatch smooths up to five recent readings and discards stale samples after a long gap. Weak signal and silence share a confirmation deadline. Alternating between the two preserves that deadline.
3. **Recovery or departure.** One valid reading at or above the selected threshold cancels that device’s confirmation and starts a fresh average. Any ready device can trigger a lock. AwayLatch groups all departures confirmed in one round before requesting a lock. Unlocking preserves selections and resets readiness for each device. A device that remains absent cannot repeatedly trigger a lock.

**Fluctuating signal can postpone locking indefinitely.** For example, with a −70 dBm threshold and a 120-second confirmation time, a reading of −70 dBm every 110 seconds during continuous monitoring cancels each confirmation even if all other readings are −74 dBm. Use the system lock command when you need to lock immediately.

The clock icon and countdown appear after 2 seconds of sustained confirmation at the 10-second setting, or 5 seconds at longer settings. The menu identifies the device with the earliest deadline among those past this display delay and shows its remaining time. During the final 5 seconds, digits appear beside the menu bar icon. The delay does not change when the Mac locks. A qualifying signal immediately clears that device’s countdown.

If A leaves and triggers a lock, B can trigger the next lock as soon as B qualifies after unlocking. When A returns and qualifies, both devices can independently trigger another lock.

### Scanning and power

When stable signals allow sampling, rounds start a quarter of the confirmation time apart. A 90-second setting gives 22.5-second intervals, and 1200 seconds gives 300-second intervals. Reaching the first missed round after departure can take up to another sampling interval. Window estimates use advertisement gaps during continuous listening, excluding the wait for the first packet. An unusually long gap needs corroboration before it changes the estimate. A round may end early once every advertisement target qualifies. Devices that have yet to qualify share these windows for rediscovery. A brief return between windows may go undetected.

Only ready devices accumulate misses. A full window without a qualifying reading counts as one miss. After three consecutive misses, continuous listening resumes. The deadline runs from the **start of the first missed round** for that device, with at least two windows of uninterrupted listening at the end. Both sampled checks and their final continuous phase accept one valid reading at or above the selected threshold.

Continuous scanning is used during initial discovery, when the windows cannot fit, and while the device submenu is open. Scanning stops if all targets supply active readings. The header and device rows use the same snapshot and request no extra scans. If a full window yields no readings, the old value disappears from both views while the last measurement stays available for the lock record. Background monitoring pauses when the screen locks, the Mac sleeps, the session becomes inactive, or no devices are selected. You can open the device submenu to discover devices with no selection.

### System confirmation and local records

[AppDelegate.swift](AwayLatch/AppDelegate.swift) coordinates monitoring, lock requests, and the menu. It distinguishes starting the screen saver from confirming a lock. If startup fails or the lock is unconfirmed after about 2 seconds, it rechecks 1 second later and retries at most once. It avoids restarting a running saver. Returning devices cancel their pending departures, and stopping monitoring cancels the request. A late system confirmation can arrive within 10 seconds for direct locks or 65 seconds for the screen saver. When the saver exits, AwayLatch gives macOS up to another 0.75 seconds to confirm the lock within the original deadline. If the screen remains unlocked, AwayLatch records the request as “Unconfirmed” and starts a separate request for any new departures during that check that are still active. The app sends one success notification only after confirmation.

[ActivityLog.swift](AwayLatch/ActivityLog.swift) keeps local files in `AwayLatch/Logs` under the user’s Application Support directory. Diagnostics use short per-process identifiers. The v3 lock history, `locks-v3.jsonl`, stores the result time, method, confirmation and retry status, plus the name, reason, and signal snapshot for each triggering device. When all entries refer to one device, its name appears once at the top. The menu marks unconfirmed locks as “Unconfirmed” and successful retries as “Retried”.

“Away” means there was a recent reading when confirmation ended, but the device had yet to meet the recovery criteria. “Lost” means there was no valid reading in the final observation window. Weak signal and silence can alternate during confirmation, so the elapsed time alone does not tell you how long the device was silent. A request involving several devices can show both reasons.

Select an entry to see the last raw and smoothed RSSI, reading source and age, threshold, configured and elapsed confirmation times, and missed scan windows for each device at the time of the BLE decision. The window expands to fit the details and scrolls only when they exceed the available screen height. A damaged signal snapshot leaves the device and reason visible.

V3 lock history and diagnostics roll off after 14 days. Cleanup checks timestamps at launch and on session restoration, then about once an hour via the monitoring watchdog. The menu reuses the latest ten results, refreshes asynchronously when the history file changes, and regroups entries as the day changes. AwayLatch does not upload these files. macOS manages its own unified log separately.

Launching a duplicate leaves the existing instance in control. Quitting requires owner authentication. If authentication is unavailable, AwayLatch stays open. System shutdown and restart remain exempt.

## Credits and license

AwayLatch is based on BLELock by Shawn Rain, which was based on BLEUnlock by Takeshi Sone. [BLELock](https://github.com/ShawnRn/BLELock) · [BLEUnlock](https://github.com/ts1/BLEUnlock)

Licensed under the MIT License. [LICENSE](LICENSE)
