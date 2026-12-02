# JunChat iOS Changes

JunChat fork release notes are recorded here. Upstream history remains in `CHANGES.md`.

## 2.0.2 (2026-12-01)

- Hardens Notification Service Extension timeout recovery, two-step ordered badge tracking, and privacy-mode notification redaction.
- Enforces CallKit VoIP push reporting compliance, lock-screen call handoff resilience, isolated audio session restoration, and WebKit call recovery.
- Preserves unsent composer drafts across rapid send/exit transitions without duplicate sends or wiping concurrent edits, and enforces strict privacy-mode copy/share/export/location/translate boundaries.
- Prevents password-change retry loops, serializes emergency/no-session sign-out without crashing, and fixes timeline provider-swap forwarding guards.
- Embeds the verified shared Element Call candidate `0.19.3-junchat.eeff92e8a3ab` (`eeff92e8a3abba844091efc829228222b12793dd`).

### Build 60 (2026-12-01)

- Finalized 2.0.2 release candidate built against shared Element Call `0.19.3-junchat.eeff92e8a3ab`.

## 2.0.1 (2026-10-07)

- Recovers incomplete microphone and camera publications without leaving stale server registrations; cancellation and recovery remain bounded.
- Adds private, account-bound call diagnostics for permissions, capture, connection, publication, encryption, playback, and background transitions.
- Batches diagnostic uploads with short-lived authorization reuse, retry backoff, and explicit indexing receipts. Chat content, media, and credentials are excluded from the call event schema.
- Requires the verified shared Element Call candidate from `1c9ccd6ddac5468d24d375b56693ed043f9f181e` and the independent diagnostics-v2 rollout. Physical call acceptance and actual store status are recorded separately from local build results.

### Build 59 (2026-12-01)

- Hardens account self-disable URL routing, call WebView lifecycle and 1:1 outgoing call timeouts, group call overlay dismissal, lockscreen CallKit activation, and call diagnostics upload safety.
- Hardens observed read-receipt serialization, NSE server-snapshot badge reconciliation, privacy mode media/forward gates and indicator parsing, room membership rollback, App Lock state transitions, and privacy manifest disclosures.
- Embeds the verified shared Element Call candidate `0.19.3-junchat.21ad4d6afe81` (`21ad4d6afe813165810684414f0c9408661f57b3`).

## 2.0.0 (2026-09-05)

- Keeps the outgoing waiting tone stopped after the call connects.
- Applies ringtone changes after the current call ends without interrupting audio.
- Recovers missing conversation summaries without crashing or clearing unread state.
- Adds guarded badge and room-membership reconciliation support. New server-dependent activation remains disabled until deployment and device acceptance pass.

### Build 57 candidate (2026-09-10)

- Sends read and fully-read markers only for messages actually observed, not unseen messages at room exit.
- Retries transient read-receipt failures without changing the observed event or marking a replacement timeline as read.
- Requires the coordinated Synapse privacy compatibility repair for server-owned green indicators and recipient-read plus 180-second expiry. Local tests are complete; deployment and physical-device acceptance are still required before publication.

## 1.9.9 (2026-08-31)

- Starts group calls with audio only and lets each participant enable video when needed.
- Animates destroyed messages out of the conversation and removes them from the timeline.

## 1.9.8 (2026-08-30)

- Refreshes conversation previews after messages are removed or expire.
- Prevents stale notification registrations from producing duplicate pushes.
- Makes incoming voice calls start on the earpiece unless speaker is selected for that call.

## 1.9.6 (2026-08-27)

- Restores call controls after they auto-hide on iOS and improves voice and video call audio stability.

## 1.9.5 (2026-08-02)

- Improves encrypted message delivery and prevents duplicate local message echoes when recipient devices are unsigned.
- Corrects app icon badge totals and strengthens read-state and notification recovery after backgrounding or process restarts.
- Restores reliable push registration through the canonical Matrix gateway path while preserving compatibility with existing users.
- Improves voice, video, and group-call joining, incoming-call presentation, media reliability, and last-participant termination.
- Adds explicit card or plain-text presentation for web links, plus link copying and message actions from rendered cards.
- Includes contact-visibility recovery, multi-message forwarding, and device-verification prompt controls.
