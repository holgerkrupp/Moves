# Documentation index

Use the instructions in the project’s agent file for precedence. Read only the documents relevant to the task; verify behavior, supported targets, and configuration against source, tests, and build settings. A guide or historical note is not proof that a feature is implemented or validated.

## Shared guidance

- [Human interface guidelines](../hig.md): UI, accessibility, and platform adaptation.
- [Agentic integration](../agentic.md): App Intents, Siri, discovery, and app skills.

## Project documents

Links below are a navigation inventory, not a statement that every document is current. Check dates, status, and evidence; prefer a current successor when one exists.

- [docs/FogOfWorld-FWSS-format.md](FogOfWorld-FWSS-format.md)
- [Documentation/CloudKitInfrastructureRelease.md](../Documentation/CloudKitInfrastructureRelease.md)
- [Documentation/CloudKitSyncIncident-2026-10.md](../Documentation/CloudKitSyncIncident-2026-10.md)
- [Documentation/ExplorationArchitecture.md](../Documentation/ExplorationArchitecture.md)
- [Documentation/ExplorationGeography.md](../Documentation/ExplorationGeography.md)
- [Documentation/ExplorationPerformance.md](../Documentation/ExplorationPerformance.md)
- [Documentation/FlightMatching.md](../Documentation/FlightMatching.md)
- [Documentation/FogOfWorldCompatibility.md](../Documentation/FogOfWorldCompatibility.md)
- [Documentation/PerformanceValidation.md](../Documentation/PerformanceValidation.md)
- [Documentation/QuickLookRoutePreview.md](../Documentation/QuickLookRoutePreview.md)
- [Documentation/SeptemberComparison.md](../Documentation/SeptemberComparison.md): current trips and routes against the rules of 14 September 2026, written by `SeptemberComparisonTests`. To compare your own days, put a Raw Location Fixes export in `LocalDays/` (ignored by git), run that test and read `LocalDays/Report.md`.
- [Documentation/SyncLatencyBenchmark.md](../Documentation/SyncLatencyBenchmark.md)
- [Documentation/UserGuide.md](../Documentation/UserGuide.md)

## Keeping guidance current

- Mark decision records and investigations as current, historical, superseded, or feasibility work when their status is known; link to the evidence or successor. Preserve historical context and avoid inventing status.
- Document implemented behavior separately from plans and issues. Record the supported platform, OS/SDK and actual validation when a capability is discussed.
- Check relative links and remove duplicated guidance when updating these documents.
