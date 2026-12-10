#!/bin/bash
#
# Tests for lib/step-usage-wrapper.sh.
#
# Run: bash tests/step_usage_wrapper_test.sh
#
# Each test runs the wrapper as lib/job.jsonnet runs it, `<shell> -c <script>
# gm-ci-usage <cgroup root> <proc cgroup file> <command>`, against a fake cgroup
# tree in a temporary directory. The tests run once for each shell in
# TEST_SHELLS. The default is `sh`, plus `dash` and `busybox sh` when they are on
# PATH. The script prints PASS or FAIL for each test and shell, and exits 1 when
# a test fails.

# shellcheck disable=SC2329 # The loop at the end calls the test functions by name.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
wrapper="$(cat "${repo_root}/lib/step-usage-wrapper.sh")"

if [[ -z "${TEST_SHELLS:-}" ]]; then
  TEST_SHELLS="sh"
  if command -v dash >/dev/null; then
    TEST_SHELLS="${TEST_SHELLS},dash"
  fi
  if command -v busybox >/dev/null; then
    TEST_SHELLS="${TEST_SHELLS},busybox sh"
  fi
fi

fails=0
overall=0

# expect_eq <description> <want> <got>
expect_eq() {
  if [[ "$2" != "$3" ]]; then
    printf '    %s: want %q, got %q\n' "$1" "$2" "$3"
    fails=$((fails + 1))
  fi
}

# make_tree <dir> <cgroup path> writes a proc cgroup file at <dir>/proc-cgroup
# with the line `0::<cgroup path>`, and cpu.stat and memory.peak files at
# <dir>/root<cgroup path without /runtime>.
make_tree() {
  local dir="$1" path="$2" files
  files="${dir}/root${path%/runtime}"
  mkdir -p "$files"
  printf '12:memory:/ignored\n0::%s\n' "$path" >"${dir}/proc-cgroup"
  printf 'usage_usec 123456\nuser_usec 100000\nsystem_usec 23456\n' >"${files}/cpu.stat"
  printf '7340032\n' >"${files}/memory.peak"
}

# run_wrapper <dir> <command> runs the wrapper with the tree in <dir>. It
# prints the stdout of the wrapper and then a line `status=<exit status>`.
run_wrapper() {
  local out rc
  # shellcheck disable=SC2086 # $shell can be two words, for example "busybox sh".
  out="$($shell -c "$wrapper" gm-ci-usage "$1/root" "$1/proc-cgroup" "$2")"
  rc=$?
  printf '%s\nstatus=%s\n' "$out" "$rc"
}

# last_lines <text> prints the last two lines: the marker and the status.
last_lines() {
  printf '%s\n' "$1" | tail -n 2 | paste -sd '|' -
}

readonly full_marker='gm-ci-usage v=1 cpu_usec=123456 mem_peak_bytes=7340032'

test_exit_status_preserved() {
  local dir="$1" code
  make_tree "$dir" /kubepods/pod/ctr
  for code in 0 1 42; do
    expect_eq "exit $code" "${full_marker}|status=${code}" \
      "$(last_lines "$(run_wrapper "$dir" "echo out; exit $code")")"
  done
  ((fails == 0))
}

test_step_output_kept() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr
  expect_eq "output" "one|two||${full_marker}|status=0" \
    "$(run_wrapper "$dir" 'echo one; echo two' | paste -sd '|' -)"
  ((fails == 0))
}

test_output_without_newline() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr
  expect_eq "output" "partial|${full_marker}|status=0" \
    "$(run_wrapper "$dir" 'printf partial' | paste -sd '|' -)"
  ((fails == 0))
}

test_command_exec() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr
  expect_eq "exec" "${full_marker}|status=3" \
    "$(last_lines "$(run_wrapper "$dir" 'exec /bin/sh -c "exit 3"')")"
  ((fails == 0))
}

test_command_trap_exit() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr
  expect_eq "trap EXIT" "bye||${full_marker}|status=5" \
    "$(run_wrapper "$dir" 'trap "echo bye" EXIT; exit 5' | paste -sd '|' -)"
  ((fails == 0))
}

test_command_set_e() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr
  expect_eq "set -e" "${full_marker}|status=1" \
    "$(last_lines "$(run_wrapper "$dir" 'set -e; false; echo not reached')")"
  ((fails == 0))
}

test_command_with_quotes_and_dollar() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr
  expect_eq "output" "a \"b\" 'c' \$HOME|${full_marker}|status=0" \
    "$(run_wrapper "$dir" "echo 'a \"b\" '\"'c'\"' \$HOME'" | grep -v '^$' | paste -sd '|' -)"
  ((fails == 0))
}

test_runtime_suffix_stripped() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr/runtime
  expect_eq "marker" "${full_marker}|status=0" \
    "$(last_lines "$(run_wrapper "$dir" true)")"
  ((fails == 0))
}

test_private_cgroup_namespace() {
  local dir="$1"
  make_tree "$dir" /
  expect_eq "marker" "${full_marker}|status=0" \
    "$(last_lines "$(run_wrapper "$dir" true)")"
  ((fails == 0))
}

test_missing_memory_peak() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr
  rm "${dir}/root/kubepods/pod/ctr/memory.peak"
  expect_eq "marker" "gm-ci-usage v=1 cpu_usec=123456|status=4" \
    "$(last_lines "$(run_wrapper "$dir" 'exit 4')" 2>&1)"
  ((fails == 0))
}

test_missing_cpu_stat() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr
  rm "${dir}/root/kubepods/pod/ctr/cpu.stat"
  expect_eq "marker" "gm-ci-usage v=1 mem_peak_bytes=7340032|status=0" \
    "$(last_lines "$(run_wrapper "$dir" true)")"
  ((fails == 0))
}

test_missing_proc_cgroup() {
  local dir="$1" out
  make_tree "$dir" /kubepods/pod/ctr
  rm "${dir}/proc-cgroup"
  out="$(run_wrapper "$dir" 'exit 42' 2>&1)"
  expect_eq "marker" "gm-ci-usage v=1|status=42" "$(last_lines "$out")"
  expect_eq "stderr lines" "0" "$(printf '%s\n' "$out" | grep -vc -e '^gm-ci-usage' -e '^status=' -e '^$')"
  ((fails == 0))
}

test_no_v2_line() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr
  printf '12:memory:/kubepods/pod/ctr\n' >"${dir}/proc-cgroup"
  expect_eq "marker" "gm-ci-usage v=1|status=0" \
    "$(last_lines "$(run_wrapper "$dir" true)")"
  ((fails == 0))
}

test_non_numeric_values_dropped() {
  local dir="$1"
  make_tree "$dir" /kubepods/pod/ctr
  printf 'max\n' >"${dir}/root/kubepods/pod/ctr/memory.peak"
  printf 'usage_usec 12x\n' >"${dir}/root/kubepods/pod/ctr/cpu.stat"
  expect_eq "marker" "gm-ci-usage v=1|status=0" \
    "$(last_lines "$(run_wrapper "$dir" true)")"
  ((fails == 0))
}

# signal_test <dir> <signal> starts the wrapper with a child that exits 7 on
# SIGTERM, sends <signal> to the wrapper, and checks the marker and the status.
# Without job control, a background command starts with SIGINT ignored, and a
# shell cannot trap a signal that is ignored at entry. `set -m` starts the
# wrapper with SIGINT not ignored, as the container runtime starts PID 1. A
# watchdog sends SIGKILL to the wrapper and its child after 10 seconds.
signal_test() {
  local dir="$1" sig="$2" out="$1/out" pid rc watchdog
  make_tree "$dir" /kubepods/pod/ctr
  set -m
  # shellcheck disable=SC2086 # $shell can be two words.
  $shell -c "$wrapper" gm-ci-usage "$dir/root" "$dir/proc-cgroup" \
    'trap "exit 7" TERM; echo ready; while :; do sleep 1; done' >"$out" &
  pid=$!
  set +m
  ( sleep 10; kill -KILL -- "-${pid}" ) >/dev/null 2>&1 &
  watchdog=$!
  for _ in $(seq 1 50); do
    grep -q ready "$out" 2>/dev/null && break
    sleep 0.1
  done
  kill "-${sig}" "$pid"
  wait "$pid"
  rc=$?
  kill "$watchdog" 2>/dev/null
  wait "$watchdog" 2>/dev/null
  expect_eq "SIG${sig}" "${full_marker}|status=7" \
    "$(last_lines "$(cat "$out"; printf 'status=%s' "$rc")")"
  ((fails == 0))
}

test_sigterm_forwarded() { signal_test "$1" TERM; }
test_sigint_forwarded() { signal_test "$1" INT; }

tests=(
  test_exit_status_preserved
  test_step_output_kept
  test_output_without_newline
  test_command_exec
  test_command_trap_exit
  test_command_set_e
  test_command_with_quotes_and_dollar
  test_runtime_suffix_stripped
  test_private_cgroup_namespace
  test_missing_memory_peak
  test_missing_cpu_stat
  test_missing_proc_cgroup
  test_no_v2_line
  test_non_numeric_values_dropped
  test_sigterm_forwarded
  test_sigint_forwarded
)

IFS=',' read -r -a shells <<<"$TEST_SHELLS"
for shell in "${shells[@]}"; do
  for t in "${tests[@]}"; do
    if (
      dir="$(mktemp -d)"
      trap 'rm -rf "$dir"' EXIT
      "$t" "$dir"
    ); then
      echo "PASS ${t} (${shell})"
    else
      echo "FAIL ${t} (${shell})"
      overall=1
    fi
  done
done

exit "$overall"
