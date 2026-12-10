#!/bin/bash
#
# Tests for lib/step-usage.sh.
#
# Run: bash tests/step_usage_test.sh
#
# Each test runs in its own subshell with stub kubectl and buildkite-agent
# commands first on PATH. The kubectl stub prints the file STUB_DIR/log and
# exits with STUB_LOGS_EXIT. The buildkite-agent stub records its arguments in
# STUB_DIR/agent.calls and exits with STUB_AGENT_EXIT. run_test passes STUB_DIR
# to the test as its first argument. The script prints PASS or FAIL for each
# test and exits 1 when a test fails.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/lib/step-usage.sh"

failures=0

# make_stubs DIR writes the stub kubectl and buildkite-agent into DIR.
make_stubs() {
  cat >"$1/kubectl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"$STUB_DIR/kubectl.calls"
cat "$STUB_DIR/log" 2>/dev/null
exit "${STUB_LOGS_EXIT:-0}"
EOF
  cat >"$1/buildkite-agent" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"$STUB_DIR/agent.calls"
exit "${STUB_AGENT_EXIT:-0}"
EOF
  chmod +x "$1/kubectl" "$1/buildkite-agent"
}

# run_test NAME FUNCTION runs FUNCTION in a subshell with a new stub directory.
run_test() {
  local name="$1" fn="$2"
  if (
    STUB_DIR="$(mktemp -d)"
    export STUB_DIR
    trap 'rm -rf "$STUB_DIR"' EXIT
    make_stubs "$STUB_DIR"
    PATH="$STUB_DIR:$PATH"
    export BUILDKITE_JOB_ID="0190-job"
    "$fn" "$STUB_DIR"
  ); then
    echo "PASS ${name}"
  else
    echo "FAIL ${name}"
    failures=$((failures + 1))
  fi
}

# expect_eq <description> <want> <got> prints the difference and returns 1 when
# <want> and <got> differ.
expect_eq() {
  if [[ "$2" != "$3" ]]; then
    printf '    %s: want %q, got %q\n' "$1" "$2" "$3"
    return 1
  fi
}

test_value_last_marker() {
  local got
  got="$(printf '%s\n' 'build output' \
    'gm-ci-usage v=1 cpu_usec=1 mem_peak_bytes=2' \
    'more output' \
    'gm-ci-usage v=1 cpu_usec=30 mem_peak_bytes=40' \
    'trailing output' | step_usage_value)"
  expect_eq "value" "v=1 cpu_usec=30 mem_peak_bytes=40" "$got"
}

test_value_partial_fields() {
  expect_eq "cpu only" "v=1 cpu_usec=5" "$(printf 'gm-ci-usage v=1 cpu_usec=5\n' | step_usage_value)" \
    && expect_eq "no fields" "v=1" "$(printf 'gm-ci-usage v=1\n' | step_usage_value)"
}

test_value_carriage_return_and_no_newline() {
  expect_eq "CRLF" "v=1 cpu_usec=5" "$(printf 'gm-ci-usage v=1 cpu_usec=5\r\n' | step_usage_value)" \
    && expect_eq "no final newline" "v=1 cpu_usec=6" "$(printf 'gm-ci-usage v=1 cpu_usec=6' | step_usage_value)"
}

test_value_rejects_other_lines() {
  local line
  # shellcheck disable=SC2016 # The $(id) text is part of a log line, not an expansion.
  for line in \
    'echo gm-ci-usage v=1 cpu_usec=5' \
    'gm-ci-usage v=1 cpu_usec=5x' \
    'gm-ci-usage v=1 cpu_usec=5 $(id)' \
    'gm-ci-usage cpu_usec=5' \
    '--- gm-ci-usage v=1'; do
    if printf '%s\n' "$line" | step_usage_value >/dev/null; then
      printf '    line %q: want no value\n' "$line"
      return 1
    fi
  done
}

test_record_sets_meta_data() {
  local stub="$1" out
  printf 'output\n\ngm-ci-usage v=1 cpu_usec=123 mem_peak_bytes=456\n' >"$stub/log"
  out="$(record_step_usage pod-1)"
  expect_eq "kubectl args" "logs pod/pod-1 --container step --tail=50" "$(cat "$stub/kubectl.calls")" \
    && expect_eq "agent args" "meta-data set gm-ci-usage:0190-job v=1 cpu_usec=123 mem_peak_bytes=456" \
      "$(cat "$stub/agent.calls")" \
    && expect_eq "output" "Step usage: v=1 cpu_usec=123 mem_peak_bytes=456" "$out"
}

test_record_logs_failure() {
  local stub="$1" out rc
  export STUB_LOGS_EXIT=1
  out="$(record_step_usage pod-1)"
  rc=$?
  expect_eq "status" 0 "$rc" \
    && expect_eq "output" "Step usage: cannot read the log of pod pod-1" "$out" \
    && expect_eq "agent calls" "no" "$([[ -e "$stub/agent.calls" ]] && echo yes || echo no)"
}

test_record_no_marker() {
  local stub="$1" out rc
  printf 'output only\n' >"$stub/log"
  out="$(record_step_usage pod-1)"
  rc=$?
  expect_eq "status" 0 "$rc" \
    && expect_eq "output" "Step usage: no gm-ci-usage line in the log of pod pod-1" "$out" \
    && expect_eq "agent calls" "no" "$([[ -e "$stub/agent.calls" ]] && echo yes || echo no)"
}

test_record_meta_data_failure() {
  local stub="$1" out rc
  printf 'gm-ci-usage v=1 cpu_usec=1\n' >"$stub/log"
  export STUB_AGENT_EXIT=1
  out="$(record_step_usage pod-1)"
  rc=$?
  expect_eq "status" 0 "$rc" \
    && expect_eq "output" "Step usage: cannot set meta-data gm-ci-usage:0190-job" "$out"
}

test_record_under_errexit() {
  local stub="$1" out
  export STUB_LOGS_EXIT=1
  out="$(set -euo pipefail; record_step_usage pod-1; echo continued)"
  expect_eq "last line" "continued" "${out##*$'\n'}"
}

test_enabled() {
  local rc=0
  BUILDKITE_COMMAND="make" BUILDKITE_PLUGIN_K8S_RECORD_STEP_USAGE="" step_usage_enabled || rc=1
  (unset BUILDKITE_PLUGIN_K8S_RECORD_STEP_USAGE; BUILDKITE_COMMAND="make" step_usage_enabled) || rc=1
  BUILDKITE_COMMAND="make" BUILDKITE_PLUGIN_K8S_RECORD_STEP_USAGE="true" step_usage_enabled || rc=1
  BUILDKITE_COMMAND="make" BUILDKITE_PLUGIN_K8S_RECORD_STEP_USAGE="False" step_usage_enabled && rc=1
  BUILDKITE_COMMAND="" BUILDKITE_PLUGIN_K8S_RECORD_STEP_USAGE="true" step_usage_enabled && rc=1
  (unset BUILDKITE_COMMAND; step_usage_enabled) && rc=1
  expect_eq "cases" 0 "$rc"
}

run_test test_value_last_marker test_value_last_marker
run_test test_value_partial_fields test_value_partial_fields
run_test test_value_carriage_return_and_no_newline test_value_carriage_return_and_no_newline
run_test test_value_rejects_other_lines test_value_rejects_other_lines
run_test test_record_sets_meta_data test_record_sets_meta_data
run_test test_record_logs_failure test_record_logs_failure
run_test test_record_no_marker test_record_no_marker
run_test test_record_meta_data_failure test_record_meta_data_failure
run_test test_record_under_errexit test_record_under_errexit
run_test test_enabled test_enabled

if ((failures > 0)); then
  exit 1
fi
