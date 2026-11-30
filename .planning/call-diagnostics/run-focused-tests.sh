#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
temporary_dir="$(mktemp -d "${TMPDIR:-/tmp}/junchat-native-diagnostics.XXXXXX")"
trap 'rm -rf "$temporary_dir"' EXIT
frameworks="$(xcode-select -p)/Platforms/MacOSX.platform/Developer/Library/Frameworks"
flags=(-swift-version 5)
if [[ "${1:-}" == "canary" ]]; then flags+=(-D JUNCHAT_CANARY); fi
swiftc "${flags[@]}" -emit-module -emit-library -enable-testing -module-name ElementX \
  -emit-module-path "$temporary_dir/ElementX.swiftmodule" -o "$temporary_dir/libElementX.dylib" \
  ElementX/Sources/Services/Diagnostics/CallDiagnosticEvent.swift \
  ElementX/Sources/Services/Diagnostics/CallDiagnosticsCollector.swift \
  ElementX/Sources/Services/Diagnostics/JunchatDiagnosticsUploader.swift
swiftc "${flags[@]}" -parse-as-library -I "$temporary_dir" -L "$temporary_dir" -lElementX \
  -load-plugin-library "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib" \
  -F "$frameworks" -Xlinker -rpath -Xlinker "$frameworks" \
  -Xlinker -rpath -Xlinker "$temporary_dir" \
  .planning/call-diagnostics/FocusedTestsMain.swift \
  UnitTests/Sources/CallDiagnosticsCollectorTests.swift \
  UnitTests/Sources/JunchatDiagnosticsUploaderTests.swift -o "$temporary_dir/FocusedTests"
"$temporary_dir/FocusedTests" "${@:2}"
