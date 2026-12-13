# Moves: Integration definitions

Request location and motion in context. Recover when permissions are denied. Keep upload services opt-in and verify HealthKit, CloudKit and background capture separately.

## Capability evidence

These are declarations, not proof of provisioning, runtime success, App Review approval or production availability.

- [MovesMac.entitlements](../Mac/MovesMac.entitlements)
- [MovesWatch.entitlements](../Moves%20Watch%20App/MovesWatch.entitlements)
- [MovesWidgets.entitlements](../Moves%20Widgets/MovesWidgets.entitlements)
- [Moves.entitlements](../Moves/Moves.entitlements)
- [QuickLookPreview.entitlements](../QuickLookPreview/QuickLookPreview.entitlements)
- [QuickLookThumbnails.entitlements](../QuickLookThumbnails/QuickLookThumbnails.entitlements)

Observed entitlement keys include `com.apple.developer.icloud-services`, `com.apple.security.application-groups`, `com.apple.developer.healthkit`, `com.apple.developer.siri`, `com.apple.developer.ubiquity-kvstore-identifier`, `com.apple.security.app-sandbox`, `com.apple.security.files.user-selected.read-only`.

## Existing integration contracts

- [agentic.md](../agentic.md)

## Definition required for a new integration

Record the user entry point; supported target and build type; input/output and data owner; permissions, secrets and retention; whether the action reads or writes; denial, offline and cancellation behavior; and an automated and real-device or service validation step as applicable. Never place secrets or personal fixture data in documentation. Treat App Intents, Shortcuts, MCP, widgets, Handoff and deep links as opt-in work, not requirements or enabled features.
