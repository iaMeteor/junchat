# Findings

- Existing JunchatDiagnosticsUploading exchanges authenticated short-lived v2
  upload sessions. Keep its endpoint and authentication behavior unchanged.
- CallScreen forwardLogs validates frame/origin before summarizing message text.
  Structured events must be intercepted there before CallDiagnostics.textSummary.
- AppCoordinator owns user-session replacement. Collector invalidation belongs
  there, before a new authenticated collector can be used.
- Canary builds disable general reporting; native call telemetry must also stay
  disabled rather than fall back to production credentials or endpoints.

## Implementation

- Strict allowlisted event enums include the additive encryption/encryption_failed
  contract correction. Unknown keys, null optionals, invalid UUID/UTC timestamps,
  unsafe counters and raw identifiers are rejected before collector admission.
- 4 KiB maximum console JSON record, 256 pending records, 64 records per upload,
  64 JS session sequence watermarks per call. Queue overflow drops new records
  without mutating any batch already in flight.
- One immutable authenticated uploader per AppCoordinator user session. Logout
  (including soft logout) and replacement invalidate and cancel the old queue.
  In-flight completion cannot retry or publish through a replacement uploader.
- Batching waits 15 seconds; teardown/background/load failure can request a
  flush. Every request attempt, including explicit flushes and backlog batches,
  is spaced at least 15 seconds apart. The parent's initial quota estimate was
  incorrect: generic legacy sessions/uploads allow 10/user/hour. The backend
  now supplies purpose-bound call tokens and separate quotas on the same paths.
  Retries reuse identical bytes/IDs after 15/30/60 seconds.
- Failed batches stay in bounded session memory until acknowledged. After four
  transient attempts (or a permanent endpoint error), a 60-second cooldown
  requires a subsequent event/flush trigger. No self-rescheduling retry loop.
  Only successful uploads remove a queue prefix; concurrent appends survive.
- Local lastUploadFailure and droppedEventCount expose redacted delivery state.
  HTTP 404 maps to endpointNotFound for both upload-session and file endpoints.
  Fixed-category MXLog.info changes are local and never invoke the automatic
  error uploader. Auth/session failure and logout still clear/invalidate data.
- Native recorder uses a fresh UUID per call. JS keeps its own RTC session UUIDs.
  These are separate streams (native and JS sequences do not collide); the
  server can correlate via authenticated user/device and timestamps. No raw
  room/user/device identifiers pass through the event bridge.
- Only trusted forwardLogs events with the exact prefix and info level are
  consumed. Structured malformed events are dropped, not sent through MXLog.
  Ordinary forwarded logs retain existing summary/error-reporter behavior.
- Native events cover permission decisions, microphone capture state/recovery,
  background/foreground, route state, widget setup/timeout/JS errors and WebKit
  navigation/process failure. No AVAudioSession ownership/routing changes.
- This is bounded best-effort in-memory telemetry, not crash-proof disk storage.
  No playback-success inference is made from connection/capture state.

## Parent Integration

- New source files require the normal project-generation step before the parent
  Xcode gate; generated project/build metadata was deliberately left untouched.
- Existing v2 multipart filename and uploader authentication/URL policy are
  unchanged. Backend should dispatch by JSON schema, not filename.
- For the exact top-level call schema, the upload-session POST includes
  X-JunChat-Diagnostics-Purpose: call. Generic reports and the multipart file
  request have no purpose header; the file request uses the opaque upload token.
- Call upload success requires ok:true and call_diagnostics accepted/duplicates
  nonnegative integer counts totaling the submitted event count. Missing/malformed
  indexing receipts (including old-server HTTP 200) become invalidResponse and
  remain queued by the collector. Generic 2xx behavior is unchanged.
- Uploader-only Retry-After handling caches separate call/generic deadlines for
  429/503 responses, for both endpoints, even when the response body exceeds its
  limit. Numeric seconds and HTTP dates are bounded to one hour; a 3600-second
  denial prevents further network attempts for that purpose during the hour.
- Backend call-session quota is 32/user/hour with 300 uploads/hour and intended
  five-minute token reuse. Call-only sessions are now cached until expires_at
  minus 30 seconds, inside the immutable uploader/login instance. Generic uploads
  still request their own new session and cannot consume/replace the call cache.
- Cache ownership uses a SHA256 fingerprint of the current Matrix token, not a
  stored plaintext Matrix credential. Every call upload checks current credentials
  before reuse and immediately before networking; fresh issuance also checks after
  its response. A token/account change aborts the old batch, never authenticates
  that batch under the new account. Unavailable credentials clear the cache.
- Cached file-upload 401 invalidates that exact token and refreshes with the same
  Matrix identity once. A second 401, fresh-token 401, or 403 never loops. Error
  bodies are not consumed for call 401; all endpoint/token/expiry checks remain.
- Cache cancellation, logout-unavailability, expiry-margin refresh, independent
  logins, generic isolation, and account switches during issuance/401 are tested.
- JUNCHAT_CANARY factory returns nil. No endpoint or credential fallback added.
- Gate suites: CallDiagnosticsCollectorTests (new, 19 tests) and
  JunchatDiagnosticsUploaderTests (27 tests, including parameterized receipt,
  purpose-isolation, quota, and 404 regressions).
