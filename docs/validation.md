# Moves: Validation guide

## First checks

Replay synthetic fixtures; use a signed device for background recording, motion permission, sync and watch; redact route coordinates in QA reports.

- Discover schemes with `xcodebuild -list -project 'Moves.xcodeproj'` on macOS, then build/test the actual affected scheme and destination. Treat a generic compile as different from a device test.
- Checked-in schemes: [Moves Mac](../Moves.xcodeproj/xcshareddata/xcschemes/Moves%20Mac.xcscheme), [Moves Watch App](../Moves.xcodeproj/xcshareddata/xcschemes/Moves%20Watch%20App.xcscheme), [Moves Widgets](../Moves.xcodeproj/xcshareddata/xcschemes/Moves%20Widgets.xcscheme), [Moves](../Moves.xcodeproj/xcshareddata/xcschemes/Moves.xcscheme).
- Repository workflows: [cloudkit-schema-preflight.yml](../.github/workflows/cloudkit-schema-preflight.yml).

## Record results

For app or host changes, record the commit, toolchain, scheme/configuration, OS/device, the path tested and whether it passed. Test a representative permission/denial or offline path when the change crosses that boundary. Consider compact width, resizing, VoiceOver, keyboard and localization as appropriate to the surface. Mark simulator-only, unsigned and synthetic checks separately; do not report real hardware, paid transactions or production services as verified unless tested.
