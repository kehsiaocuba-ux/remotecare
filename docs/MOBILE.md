# Mobile agents

Both mobile agents speak the same protocol as the desktop agent (see PROTOCOL.md), so they appear in
the same console list and use the same windows. What they can do is bounded by what Android and iOS
allow *any* third-party app to do. TeamViewer, AnyDesk and others have exactly the same limits.

## Android (`mobile/android`)

| Feature | How | User action needed |
|---|---|---|
| Device info, storage, battery, network | framework APIs | - |
| Files | shared storage (`/storage/emulated/0`) | "Allow access to all files" (Android 11+) |
| Shell | `/system/bin/sh` inside the app sandbox (`getprop`, `df`, `ping`, `ls`...) | - |
| **View screen** | MediaProjection -> VirtualDisplay -> JPEG | Approve Android's "start recording/casting" dialog for each sharing session |
| **Control** | AccessibilityService: click = tap, drag = swipe, hold = long-press, wheel = scroll, right-click = Back, typing = text into the focused field, plus an *Android* menu with Back/Home/Recents/Notifications/Quick settings/Power/Lock/Screenshot | Enable "RemoteCare remote control" in Settings -> Accessibility (once) |
| Processes | Not possible: Android 7+ hides other apps' processes | - |

Flow: the user pastes the enrollment code in the app and taps **Connect**. A persistent
notification shows the agent is running. When you click **View/Control** in the console, the phone
shows "Support wants to see your screen". The user taps it and approves, and the stream starts.
(If they already tapped *Share my screen now*, it starts immediately.) The user can stop sharing from the
notification at any time. The agent restarts after reboot if it was connected.

### Build

* Android Studio (current version): *File -> Open* `mobile/android`, wait for the Gradle sync, then
  *Build -> Build App Bundle(s) / APK(s) -> Build APK(s)*. The APK is written to
  `app/build/outputs/apk/debug/app-debug.apk`. Android Studio bundles the JDK and downloads SDK 34.
  There are no third-party dependencies (Android Gradle Plugin 8.5, Kotlin 2.0, Gradle 8.7).
* If Android Studio complains about the Gradle wrapper: *Settings -> Build, Execution, Deployment ->
  Build Tools -> Gradle*, set the distribution to "Wrapper" (it reads `gradle/wrapper/gradle-wrapper.properties`).
* Command line (after `gradle wrapper` has created `gradlew`): `./gradlew assembleDebug`.
* Minimum Android 8.0 (API 26), target Android 14 (API 34). For production, sign a release build with
  your own key.
* The phone must reach the console: use the console PC's LAN IP (not 127.0.0.1) in "Add computer" and
  allow TCP 47900 in the PC's firewall.

### Notes

* **Google Play policy** restricts the Accessibility API for apps that are not accessibility tools.
  Distribute the agent privately: MDM / Managed Google Play private app, or sideloading. Without the
  accessibility service, view-only support still works.
* Android 14 requires a fresh user approval for each screen-capture session. This cannot be
  bypassed, by design.
* Foreground service types: `specialUse` (connection) + `mediaProjection` (while sharing).

## iOS / iPadOS (`mobile/ios`)

What Apple allows, and therefore what the iOS agent does:

| Feature | Status |
|---|---|
| Device info (model, iOS version, storage, RAM, uptime) | Yes |
| Files | Yes, limited to the app's *Documents* folder, which the user sees in **Files -> On My iPhone -> RemoteCare** and can drop files into |
| **View screen** | Yes, via a **ReplayKit Broadcast Upload Extension**. The user starts it (in-app button or Control Center -> Screen Recording -> RemoteCare) and it appears in the console as "<device> (screen broadcast)". |
| Control (touch/keyboard) | No: iOS has no API for remote input. Talk the user through it while you watch their screen. |
| Processes, shell | No: not available to apps |
| Background connection | Partial: iOS suspends apps in the background. The app's connection lives while it is in the foreground, and the broadcast extension keeps its own connection while it is broadcasting. |

For real fleet management of iPhones/iPads (inventory, app deployment, restrictions, lock/wipe),
use **MDM** (Apple Business Manager + Intune, Jamf, Kandji, Mosyle...). RemoteCare covers the
interactive "show me your screen / send me that file" support case.

### Build

~~~bash
brew install xcodegen
cd mobile/ios
# edit project.yml: bundle ids, App Group (also AgentConfig.appGroup in Config.swift
# and BroadcastPicker.extensionBundleId in App/RemoteCareAgentApp.swift)
xcodegen
open RemoteCareAgent.xcodeproj      # set your Team for both targets, run on a device
~~~

Both targets need the same **App Group** (the extension reads the enrollment from it).
Broadcast extensions are limited to about 50 MB of RAM, so the broadcaster downsizes frames to at most
1280 px.

> The Swift sources were written against the iOS 15+ SDK (Network.framework, CryptoKit,
> ReplayKit) but could not be compiled in the environment where this project was produced.
> Expect to fix minor compiler nits on the first Xcode build. The protocol logic mirrors the Android
> implementation, which *was* compiled and verified against the Python console.
