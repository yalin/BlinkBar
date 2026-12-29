# Blink Bar

A small macOS menu bar app that shows the live view of one Blink camera.
Click the icon to watch, click again to stop.

This is an unofficial personal project. It is not made, supported or endorsed
by Blink or Amazon. It uses Blink's private API, identifies itself during
sign-in the way Blink's iPhone app does, and may stop working at any time.
Check Blink's terms before you use it.

## Features

- Live video in a popover, with a LIVE label only while video is arriving
- Optional **Press a button to go live** mode: shows the last photo first and
  leaves the camera asleep until you press **Watch Live**
- Camera picker, launch at login, and automatic stop after a few minutes
- Stops when the popover closes, the screen locks, the Mac sleeps or the app quits

There is no audio, recording, motion alerts or arming.

## Build

Requires macOS 14 or later and Swift 6 (Xcode 16 or its Command Line Tools).
There are no third-party dependencies.

```sh
./build-app.sh
open "Blink Bar.app"
```

The app is signed for the Mac that builds it, so macOS may ask for Keychain
access again after each build. To run the tests (needs Xcode):

```sh
swift test
```

If that cannot find the `Testing` module, Command Line Tools are selected. Use
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test`.

## Privacy and security

- The password is used for the sign-in request and never saved. Session tokens
  and a random device ID are kept in the macOS Keychain.
- The app does not save video or photos.
- Sign-in and API calls use normal TLS validation.
- **One exception:** Blink's older live view relays use a self-signed
  certificate. If normal validation fails for a relay, the app accepts only the
  one known public key, on that connection alone. Any other certificate is
  rejected before anything is sent.

## Known limits

Some cameras are served by newer relays (`*.rms.blink.amazon.dev`) that are
reported to reject unofficial apps. Live view does not work with those.

## Credits

- Protocol details: [blinkpy](https://github.com/fronzbot/blinkpy) (MIT) and
  ha-blink-plus (Apache-2.0)
- Public key of the older relays: roomglance (MIT)
- Menu bar icon: [Lucide](https://lucide.dev) (ISC, notice in `StatusIcon.swift`)
