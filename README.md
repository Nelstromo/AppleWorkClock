# AppleWorkClock
A simple clock that tracks active time and provides a small pomodoro timer

A lightweight macOS menu bar app. No Xcode project, no dependencies, no admin rights.

## Features
- **Work time (`TW: 02:14`)** counts only while the display is on, the screen is unlocked, and you've used the mouse or keyboard in the last 6 minutes. After 6 idle minutes it stops and removes those minutes. Resets at midnight.
- **Google Meet counts as active.** A focused Chrome tab on meet.google.com, or the installed Google Meet app, keeps the clock running while you sit still in a meeting.
- **Pomodoro (`F: 24:58` / `B: 03:29`)** with adjustable focus and break lengths, pause, skip and stop, all from the widget's menu.
- **Soft gong** when a segment ends and when the next one starts, with a 15-second grace period before the next segment starts automatically.
- **Starts at login** on its own after the first run.

## Build
```
swiftc -O ScreenTime.swift -o ScreenTime \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist
```
`Info.plist` is embedded in the binary so macOS can ask permission to read Chrome's active tab.

If the build fails with "this SDK is not supported by the compiler", point it at an older SDK:
`-sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk`

## Run
Put the binary somewhere permanent (e.g. `~/bin`) and run it once:
```
nohup ~/bin/ScreenTime >/dev/null 2>&1 &
```
It writes `~/Library/LaunchAgents/com.user.screentime.plist`, so macOS starts it at every login.

## Update
```
pkill -x ScreenTime
# rebuild as above, then:
launchctl bootout gui/$(id -u)/com.user.screentime 2>/dev/null
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.user.screentime.plist
```

## Permissions
The first time you're idle with Chrome in front, macOS asks "ScreenTime wants to control Google Chrome." Click OK. This is a per-user permission (System Settings > Privacy & Security > Automation), not an admin one.

## Uninstall
```
pkill -x ScreenTime
launchctl bootout gui/$(id -u)/com.user.screentime 2>/dev/null
rm ~/Library/LaunchAgents/com.user.screentime.plist
```
