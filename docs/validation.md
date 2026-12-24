# Moves: Validation guide

## First checks

Replay synthetic fixtures; use a signed device for background recording, motion permission, sync and watch; redact route coordinates in QA reports.

- Discover schemes with `xcodebuild -list -project 'Moves.xcodeproj'` on macOS, then build/test the actual affected scheme and destination. Treat a generic compile as different from a device test.
- Build the [Moves scheme](../Moves.xcodeproj/xcshareddata/xcschemes/Moves.xcscheme) for both iOS and macOS. The checked-in `Moves Mac` scheme references a target ID absent from the current project. Separate schemes cover [Moves Watch App](../Moves.xcodeproj/xcshareddata/xcschemes/Moves%20Watch%20App.xcscheme) and [Moves Widgets](../Moves.xcodeproj/xcshareddata/xcschemes/Moves%20Widgets.xcscheme).
- Repository workflows: [cloudkit-schema-preflight.yml](../.github/workflows/cloudkit-schema-preflight.yml).

## Record results

For app or host changes, record the commit, toolchain, scheme/configuration, OS/device, the path tested and whether it passed. Test a representative permission/denial or offline path when the change crosses that boundary. Consider compact width, resizing, VoiceOver, keyboard and localization as appropriate to the surface. Mark simulator-only, unsigned and synthetic checks separately; do not report real hardware, paid transactions or production services as verified unless tested.

## Background recording on iPhone

- With Always location access, compare a short locked-screen walk after a long stationary period with automatic route tracking on and off. Compare idle battery and passive callback counts. The tracking diagnostics report standard-update state and pause/restart counts.
- During an active drive, confirm the timeline updates as fixes arrive. Check manual stop and scheduled expiry, including an overnight session and a run with automatic gap filling off.
- Compare a known motion-only out-and-back with a GPS-recorded loop. Check the pedometer distance and steps where available, and inspect the map and the recorded-track export.
- Record signed-device results in [#199](https://github.com/holgerkrupp/Moves/issues/199).
