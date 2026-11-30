# Progress

- 2026-10-07: Clean fix/privacy-read-receipts at d6540e82f. Created
  fix/call-diagnostics. Inspected uploader, call bridge and lifecycle code.
- No Xcode builds, production operations, releases or version changes.
- Added two production diagnostic types, DI through existing coordinators,
  trusted console interception, native call-stage observations and 16 focused
  Swift Testing tests (including parameterized privacy/auth failure cases).
- Pure production sources pass swiftc strict-concurrency type checking with
  warnings as errors. All nine edited/added Swift files pass parse, SwiftFormat
  lint and SwiftLint.
- Standalone Swift test harness uses only the diagnostic source files plus the
  existing uploader and the new test file; no app/Xcode full gate. It builds in
  mktemp storage removed by EXIT trap, including compilation failure.
- Harness setup fixes: Bash 3 empty arrays under nounset needed a nonempty base
  flag; standalone swiftc needed the installed TestingMacros plugin explicitly.
- SwiftLint type-size limits required extracting the session-change observer
  and diagnostic WebView helpers into same-file extensions. No lint suppression.
- A fixed 5.2-second auto-batch assertion was too tight under concurrent tests;
  replaced it with bounded polling for actual delivery (no manual-flush masking).
  Isolated automatic batching check passed at 5.04 seconds. Final normal/canary
  suite reruns were green before the following integration refinements.
- Parent quota note: increased batch cadence to 15 seconds; all sends, retries
  and explicit flushes share the same monotonic minimum interval. Added a clock
  seam and rate-budget regression without adding production configuration.
- Parent review caught failed-batch removal after retry exhaustion. Added a
  failing test (4 observed assertion failures on the previous implementation),
  then retained unacknowledged records behind a 60-second cooldown until a new
  trigger. Capacity drop count and concurrent-append retention are now tested.
- Added explicit local endpointNotFound classification and change-only info
  logging, with tests for both v2 404 endpoints and nonrecursive collector state.
- Final production sources settled: 27 tests in 2 suites pass in the normal
  standalone run. Canary run outcome recorded below. SwiftLint/SwiftFormat and
  parse cover all 11 changed/new Swift files; pure diagnostic sources also pass
  strict-concurrency type checking with warnings as errors.
- Final canary run: all 27 tests in both suites passed (15.288 seconds), including
  the disabled canary factory. Normal run: 27 passed (15.283 seconds).
- Code is ready for parent xcodegen/full Xcode gate. No Xcode invocation, release,
  version mutation, push or production operation performed. Temporary compiled
  standalone modules/binaries were removed by the harness EXIT trap.

## Narrow uploader integration follow-up

- Scope remains JunchatDiagnosticsUploader.swift, its tests and these notes.
  Parent-generated Xcode project and all other native source remain untouched.
- Added exact-schema call-purpose session header, preserving opaque file token,
  multipart body, paths, authentication and URL/response-size bounds.
- Added indexing receipt validation; observed red tests for missing call purpose
  (1 failure) and old/generic HTTP 200 acknowledgements (12 fixture failures),
  then all uploader receipt/header tests passed after implementation.
- Added per-uploader, purpose-isolated, bounded Retry-After cooldown for 429/503;
  tests use a clock to verify full 3600-second suppression, excessive-header
  clamping, HTTP-date parsing, malformed headers and response-size safety.
- Focused uploader suite: 17 tests green in normal and canary configurations.
  Final SwiftLint/SwiftFormat and strict-concurrency typecheck are clean. No Xcode
  invocation and no edits to collector, bridge, routing, or application wiring.

## Call-only upload session reuse

- Reopened only uploader/tests/notes for 32 call sessions vs 300 uploads per hour.
  Added a cache scoped to the immutable uploader/login, with a 30-second expiry
  margin and SHA256 current-Matrix-token binding. Generic sessions remain fresh.
- Cache reuse and one-time 401 refresh first reproduced failures on the old
  implementation. The initial negative test dereferenced absent request entries;
  changed it to a throwing count requirement before checking headers, then reran
  the red case normally. Harness temporary outputs were removed on both exits.
- Call requests revalidate binding after issuance and before networking. Cached
  401 refresh is limited to one Matrix-authenticated attempt under the same token;
  logout, cancellation, 403 and account-switch behavior have focused regressions.
- Normal and canary standalone uploader suites: all 27 tests passed in each
  configuration. SwiftLint/SwiftFormat and strict concurrency checks clean.
- Parent full 1738-test result and generated files were not touched. No Xcode
  invocation or broad unchanged test rerun by this task.
