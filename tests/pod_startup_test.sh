#!/bin/bash
#
# Tests for lib/pod-startup.sh.
#
# Run: bash tests/pod_startup_test.sh
#
# Each test runs in its own subshell with a stub kubectl first on PATH. The
# stub prints the file STUB_DIR/pod and exits with STUB_KUBECTL_EXIT. The script
# prints PASS or FAIL for each test and exits 1 when a test fails.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/lib/pod-startup.sh"

failures=0

# make_stubs DIR writes the stub kubectl into DIR.
make_stubs() {
  cat >"$1/kubectl" <<'EOF'
#!/bin/bash
cat "$STUB_DIR/pod" 2>/dev/null
[[ "${STUB_KUBECTL_EXIT:-0}" -ne 0 ]] && echo "error: pods \"$3\" not found" >&2
exit "${STUB_KUBECTL_EXIT:-0}"
EOF
  chmod +x "$1/kubectl"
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

# A pod that waited 600 s for a node and ran its step to the end.
readonly full_pod='{
  "metadata": {"creationTimestamp": "2026-12-17T10:00:00Z"},
  "spec": {"nodeName": "aks-builders-12345678-vmss000003"},
  "status": {
    "conditions": [
      {"type": "PodReadyToStartContainers", "status": "True", "lastTransitionTime": "2026-12-17T10:10:03Z"},
      {"type": "Initialized", "status": "True", "lastTransitionTime": "2026-12-17T10:10:20Z"},
      {"type": "Ready", "status": "False", "lastTransitionTime": "2026-12-17T10:30:00Z"},
      {"type": "PodScheduled", "status": "True", "lastTransitionTime": "2026-12-17T10:10:00Z"}
    ],
    "containerStatuses": [
      {"name": "step", "state": {"terminated": {"exitCode": 0, "startedAt": "2026-12-17T10:10:22Z"}}}
    ]
  }
}'

test_report_full() {
  local want
  want="Node: aks-builders-12345678-vmss000003
  wait for node:   600s
  sandbox:         3s
  init containers: 17s
  step start:      2s
  total:           622s"
  expect_eq "report" "$want" "$(pod_startup_report <<<"$full_pod")"
}

test_report_running_step() {
  local pod got
  pod="$(jq '.status.containerStatuses[0].state = {"running": {"startedAt": "2026-12-17T10:10:25Z"}}' <<<"$full_pod")"
  got="$(pod_startup_report <<<"$pod")"
  expect_eq "step start line" "  step start:      5s" "$(sed -n 5p <<<"$got")"
}

test_report_missing_condition() {
  local pod got
  pod="$(jq 'del(.status.conditions[] | select(.type == "PodReadyToStartContainers"))' <<<"$full_pod")"
  got="$(pod_startup_report <<<"$pod")"
  expect_eq "sandbox line" "  sandbox:         n/a" "$(sed -n 3p <<<"$got")" \
    && expect_eq "init line" "  init containers: n/a" "$(sed -n 4p <<<"$got")" \
    && expect_eq "total line" "  total:           622s" "$(sed -n 6p <<<"$got")"
}

test_report_false_condition() {
  local pod got
  pod="$(jq '(.status.conditions[] | select(.type == "PodScheduled") | .status) = "False"' <<<"$full_pod")"
  got="$(pod_startup_report <<<"$pod")"
  expect_eq "wait line" "  wait for node:   n/a" "$(sed -n 2p <<<"$got")"
}

test_report_unscheduled_pod() {
  local got
  got="$(pod_startup_report <<<'{"metadata": {"creationTimestamp": "2026-12-17T10:00:00Z"}, "spec": {}, "status": {}}')"
  expect_eq "node line" "Node: n/a" "$(sed -n 1p <<<"$got")" \
    && expect_eq "total line" "  total:           n/a" "$(sed -n 6p <<<"$got")"
}

test_print_reads_pod() {
  local stub="$1" got
  printf '%s' "$full_pod" >"$stub/pod"
  got="$(print_pod_startup pod-1)"
  expect_eq "header" "--- :kubernetes: Pod startup" "$(sed -n 1p <<<"$got")" \
    && expect_eq "wait line" "  wait for node:   600s" "$(sed -n 3p <<<"$got")"
}

test_print_kubectl_failure() {
  local rc
  export STUB_KUBECTL_EXIT=1
  print_pod_startup pod-1 >"$1/out"
  rc=$?
  expect_eq "status" 0 "$rc" \
    && expect_eq "note" "Pod startup: cannot read pod pod-1: error: pods \"pod-1\" not found" "$(sed -n 2p "$1/out")"
}

test_print_bad_json() {
  local rc
  printf 'not json' >"$1/pod"
  print_pod_startup pod-1 >"$1/out"
  rc=$?
  expect_eq "status" 0 "$rc" \
    && expect_eq "note" "Pod startup: cannot read the conditions of pod pod-1" "$(sed -n 2p "$1/out")"
}

test_print_under_errexit() {
  local out
  export STUB_KUBECTL_EXIT=1
  out="$(set -euo pipefail; print_pod_startup pod-1; echo continued)"
  expect_eq "last line" "continued" "${out##*$'\n'}"
}

test_report_snapshot_keeps_sandbox_time() {
  local snapshot final got
  snapshot="$full_pod"
  final="$(jq '(.status.conditions[] | select(.type == "PodReadyToStartContainers"))
    |= (.status = "False" | .lastTransitionTime = "2026-12-17T10:30:01Z")' <<<"$full_pod")"
  got="$(printf '%s\n%s\n' "$snapshot" "$final" | pod_startup_report)"
  expect_eq "sandbox line" "  sandbox:         3s" "$(sed -n 3p <<<"$got")" \
    && expect_eq "init line" "  init containers: 17s" "$(sed -n 4p <<<"$got")"
}

test_report_newest_document_wins() {
  local snapshot got
  snapshot="$(jq 'del(.status.containerStatuses) | .spec.nodeName = "old-node"' <<<"$full_pod")"
  got="$(printf '%s\n%s\n' "$snapshot" "$full_pod" | pod_startup_report)"
  expect_eq "node line" "Node: aks-builders-12345678-vmss000003" "$(sed -n 1p <<<"$got")" \
    && expect_eq "step start line" "  step start:      2s" "$(sed -n 5p <<<"$got")"
}

test_print_uses_snapshot() {
  local stub="$1" got
  printf '%s' "$full_pod" >"$stub/pod"
  save_pod_startup_snapshot pod-1
  jq '(.status.conditions[] | select(.type == "PodReadyToStartContainers") | .status) = "False"' \
    <<<"$full_pod" >"$stub/pod"
  got="$(print_pod_startup pod-1)"
  expect_eq "sandbox line" "  sandbox:         3s" "$(sed -n 4p <<<"$got")"
}

test_print_without_snapshot() {
  local stub="$1" got
  export STUB_KUBECTL_EXIT=1
  save_pod_startup_snapshot pod-1
  expect_eq "snapshot" "" "$pod_startup_snapshot" || return 1
  export STUB_KUBECTL_EXIT=0
  printf '%s' "$full_pod" >"$stub/pod"
  got="$(print_pod_startup pod-1)"
  expect_eq "wait line" "  wait for node:   600s" "$(sed -n 3p <<<"$got")"
}

run_test test_report_full test_report_full
run_test test_report_snapshot_keeps_sandbox_time test_report_snapshot_keeps_sandbox_time
run_test test_report_newest_document_wins test_report_newest_document_wins
run_test test_print_uses_snapshot test_print_uses_snapshot
run_test test_print_without_snapshot test_print_without_snapshot
run_test test_report_running_step test_report_running_step
run_test test_report_missing_condition test_report_missing_condition
run_test test_report_false_condition test_report_false_condition
run_test test_report_unscheduled_pod test_report_unscheduled_pod
run_test test_print_reads_pod test_print_reads_pod
run_test test_print_kubectl_failure test_print_kubectl_failure
run_test test_print_bad_json test_print_bad_json
run_test test_print_under_errexit test_print_under_errexit

if ((failures > 0)); then
  exit 1
fi
