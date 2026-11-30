#!/usr/bin/env bash

set -euo pipefail

readonly script_name="$(basename "$0")"
readonly minimum_free_gib="${ELEMENTX_MIN_FREE_GIB:-80}"
readonly maximum_cache_gib="${ELEMENTX_MAX_CACHE_GIB:-40}"
readonly maximum_total_cache_gib="${ELEMENTX_MAX_TOTAL_CACHE_GIB:-120}"
readonly isolated_build="${ELEMENTX_ISOLATED_BUILD:-0}"

fail() {
    printf '%s: %s\n' "$script_name" "$*" >&2
    exit 1
}

require_nonnegative_integer() {
    local name="$1"
    local value="$2"

    case "$value" in
        ''|*[!0-9]*) fail "$name must be a non-negative integer, got '$value'." ;;
    esac
}

require_nonnegative_integer ELEMENTX_MIN_FREE_GIB "$minimum_free_gib"
require_nonnegative_integer ELEMENTX_MAX_CACHE_GIB "$maximum_cache_gib"
require_nonnegative_integer ELEMENTX_MAX_TOTAL_CACHE_GIB "$maximum_total_cache_gib"

repository_root="$(git rev-parse --show-toplevel 2>/dev/null)" || \
    fail "run this script from an Element X iOS Git worktree."

cache_key="$(printf '%s' "$repository_root" | shasum -a 256 | awk '{ print substr($1, 1, 12) }')"
cache_root="${ELEMENTX_DERIVED_DATA_ROOT:-$HOME/Library/Developer/Xcode/DerivedData}"
stable_derived_data_path="$cache_root/ElementX-worktree-$cache_key"

check_cache_budgets() {
    local candidate
    local measurement
    local cache_size_kib=0
    local cache_size_gib
    local maximum_cache_kib="$((maximum_cache_gib * 1024 * 1024))"
    local maximum_total_cache_kib="$((maximum_total_cache_gib * 1024 * 1024))"
    local total_cache_size_kib=0
    local total_cache_size_gib

    for candidate in "$cache_root"/ElementX-*; do
        [[ -d "$candidate" ]] || continue
        if ! measurement="$(du -sk "$candidate" 2>/dev/null | awk 'NR == 1 { print $1 }')"; then
            printf '%s: could not measure cache safely: %s\n' "$script_name" "$candidate" >&2
            return 1
        fi
        case "$measurement" in
            ''|*[!0-9]*)
                printf '%s: cache measurement was not an integer for %s\n' "$script_name" "$candidate" >&2
                return 1
                ;;
        esac

        total_cache_size_kib="$((total_cache_size_kib + measurement))"
        if [[ "$candidate" == "$stable_derived_data_path" ]]; then
            cache_size_kib="$measurement"
        fi
    done

    if (( cache_size_kib > maximum_cache_kib )); then
        cache_size_gib="$((cache_size_kib / 1024 / 1024))"
        printf '%s: stable cache is %s GiB; inspect it before exceeding the %s GiB budget: %s\n' \
            "$script_name" "$cache_size_gib" "$maximum_cache_gib" "$stable_derived_data_path" >&2
        return 1
    fi
    if (( total_cache_size_kib > maximum_total_cache_kib )); then
        total_cache_size_gib="$((total_cache_size_kib / 1024 / 1024))"
        printf '%s: ElementX caches total %s GiB; inspect them before exceeding the %s GiB budget under %s\n' \
            "$script_name" "$total_cache_size_gib" "$maximum_total_cache_gib" "$cache_root" >&2
        return 1
    fi

    return 0
}

process_start_for_pid() {
    local pid="$1"
    local process_start

    if ! process_start="$(ps -o lstart= -p "$pid" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"; then
        return 1
    fi
    [[ -n "$process_start" ]] || return 1
    printf '%s\n' "$process_start"
}

check_orphaned_temporary_outputs() {
    local temporary_root="${TMPDIR:-/tmp}"
    local candidate
    local owner_pid
    local owner_start
    local current_start
    local found_orphan=0

    for candidate in "$temporary_root"/elementx-derived-data.* \
            "$temporary_root"/elementx-xcresult.*; do
        [[ -d "$candidate" ]] || continue
        owner_pid="$(sed -n '1p' "$candidate/.owner-pid" 2>/dev/null || true)"
        owner_start="$(sed -n '1p' "$candidate/.owner-start" 2>/dev/null || true)"
        if [[ "$owner_pid" =~ ^[0-9]+$ ]] && kill -0 "$owner_pid" 2>/dev/null; then
            if current_start="$(process_start_for_pid "$owner_pid")" && \
                    [[ -n "$owner_start" && "$current_start" == "$owner_start" ]]; then
                continue
            fi
        fi

        printf '%s: orphaned temporary build output requires inspection: %s\n' \
            "$script_name" "$candidate" >&2
        found_orphan=1
    done

    (( found_orphan == 0 ))
}

if [[ "${1:-}" == "--print-paths" && "$#" -eq 1 ]]; then
    printf 'repository_root=%s\n' "$repository_root"
    printf 'derived_data_path=%s\n' "$stable_derived_data_path"
    exit 0
fi

[[ "$#" -gt 0 ]] || fail "usage: $script_name <xcodebuild arguments>"

for argument in "$@"; do
    case "$argument" in
        -derivedDataPath|-derivedDataPath=*|-resultBundlePath|-resultBundlePath=*)
            fail "do not pass $argument; this wrapper owns build and result paths."
            ;;
    esac
done

available_kib="$(df -Pk "$repository_root" | awk 'NR == 2 { print $4 }')"
minimum_free_kib="$((minimum_free_gib * 1024 * 1024))"
if (( available_kib < minimum_free_kib )); then
    available_gib="$((available_kib / 1024 / 1024))"
    fail "only ${available_gib} GiB is free; ${minimum_free_gib} GiB is required before an Xcode build."
fi

mkdir -p "$cache_root"
check_orphaned_temporary_outputs || \
    fail "remove only confirmed generated orphan paths before starting another build."

derived_data_path="$stable_derived_data_path"
isolated_derived_data_path=""
lock_directory=""
lock_acquired=0
result_directory=""
xcodebuild_pid=""
owner_process_start="$(process_start_for_pid "$$")" || \
    fail "could not record the wrapper process start time."

cleanup() {
    local original_status=$?
    trap - EXIT HUP INT TERM
    set +e

    if [[ -n "$xcodebuild_pid" ]]; then
        terminate_process_group "$xcodebuild_pid" TERM
        xcodebuild_pid=""
    fi

    if [[ -n "$result_directory" && -d "$result_directory" ]]; then
        rm -rf -- "$result_directory"
    fi

    if [[ -n "$isolated_derived_data_path" && -d "$isolated_derived_data_path" ]]; then
        rm -rf -- "$isolated_derived_data_path"
    fi

    if (( lock_acquired == 1 )); then
        rm -f -- "$lock_directory/pid"
        rmdir "$lock_directory" 2>/dev/null || true
    fi

    exit "$original_status"
}

terminate_process_group() {
    local process_group="$1"
    local signal_name="$2"
    local attempt

    kill -"$signal_name" -- "-$process_group" 2>/dev/null || true
    for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        if ! kill -0 -- "-$process_group" 2>/dev/null; then
            break
        fi
        sleep 0.1
    done
    if kill -0 -- "-$process_group" 2>/dev/null; then
        kill -KILL -- "-$process_group" 2>/dev/null || true
    fi
    wait "$process_group" 2>/dev/null || true
}

forward_signal() {
    local signal_name="$1"
    local signal_status="$2"
    local child_signal="$signal_name"

    trap - HUP INT TERM
    if [[ "$signal_name" == "INT" ]]; then
        child_signal="TERM"
    fi

    if [[ -n "$xcodebuild_pid" ]]; then
        terminate_process_group "$xcodebuild_pid" "$child_signal"
        xcodebuild_pid=""
    fi

    exit "$signal_status"
}

trap cleanup EXIT
trap 'forward_signal HUP 129' HUP
trap 'forward_signal INT 130' INT
trap 'forward_signal TERM 143' TERM

lock_root="${TMPDIR:-/tmp}/elementx-xcodebuild-locks"
mkdir -p "$lock_root"
lock_directory="$lock_root/global.lock"

if ! mkdir "$lock_directory" 2>/dev/null; then
    owner_pid="$(sed -n '1p' "$lock_directory/pid" 2>/dev/null || true)"
    if [[ "$owner_pid" =~ ^[0-9]+$ ]] && kill -0 "$owner_pid" 2>/dev/null; then
        fail "another ElementX Xcode build is already running under PID $owner_pid."
    fi
    if [[ "$owner_pid" =~ ^[0-9]+$ ]]; then
        rm -f -- "$lock_directory/pid"
        rmdir "$lock_directory" 2>/dev/null || \
            fail "stale global build lock could not be removed safely: $lock_directory"
        mkdir "$lock_directory" 2>/dev/null || \
            fail "another build acquired the global lock while the stale lock was removed."
    else
        fail "global build lock has no valid owner; inspect it before removal: $lock_directory"
    fi
fi

lock_acquired=1
if ! printf '%s\n' "$$" > "$lock_directory/pid"; then
    fail "could not record the global build-lock owner: $lock_directory"
fi

check_cache_budgets || exit 1

if [[ "$isolated_build" == "1" ]]; then
    isolated_derived_data_path="$(mktemp -d "${TMPDIR:-/tmp}/elementx-derived-data.XXXXXX")"
    printf '%s\n' "$$" > "$isolated_derived_data_path/.owner-pid"
    printf '%s\n' "$owner_process_start" > "$isolated_derived_data_path/.owner-start"
    derived_data_path="$isolated_derived_data_path"
elif [[ "$isolated_build" == "0" ]]; then
    derived_data_path="$stable_derived_data_path"
else
    fail "ELEMENTX_ISOLATED_BUILD must be 0 or 1."
fi

result_directory="$(mktemp -d "${TMPDIR:-/tmp}/elementx-xcresult.XXXXXX")"
printf '%s\n' "$$" > "$result_directory/.owner-pid"
printf '%s\n' "$owner_process_start" > "$result_directory/.owner-start"
result_bundle_path="$result_directory/result.xcresult"

printf 'DerivedData: %s\n' "$derived_data_path"
printf 'Temporary result bundle: %s (removed on exit)\n' "$result_bundle_path"

set +e
set -m
xcodebuild "$@" \
    -derivedDataPath "$derived_data_path" \
    -resultBundlePath "$result_bundle_path" &
xcodebuild_pid=$!
set +m
wait "$xcodebuild_pid"
xcodebuild_status=$?
xcodebuild_pid=""
set -e

cache_budget_status=0
check_cache_budgets || cache_budget_status=$?

if (( xcodebuild_status != 0 )); then
    exit "$xcodebuild_status"
fi

exit "$cache_budget_status"
