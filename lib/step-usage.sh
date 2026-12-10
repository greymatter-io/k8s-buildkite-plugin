#!/bin/bash
#
# Step usage meta-data.
#
# hooks/command sources this file. lib/step-usage-wrapper.sh prints one marker
# line at the end of the step container log:
#
#   gm-ci-usage v=1 cpu_usec=<n> mem_peak_bytes=<n>
#
# record_step_usage reads the last marker line from the step container log and
# stores its key=value part in the build meta-data key
# `gm-ci-usage:<BUILDKITE_JOB_ID>`. A failure prints one note line and returns 0,
# so it does not change the exit status of the job.

# The number of seconds that each kubectl or buildkite-agent call can take.
readonly step_usage_call_timeout_sec=30

# step_usage_enabled returns 0 when lib/job.jsonnet wraps the step command:
# BUILDKITE_COMMAND is not empty and `record-step-usage` is not false.
# Buildkite does not put plugin.yml defaults in the environment, so an unset
# option takes the documented default, true.
step_usage_enabled() {
  [[ -n "${BUILDKITE_COMMAND:-}" ]] || return 1
  case "${BUILDKITE_PLUGIN_K8S_RECORD_STEP_USAGE:-true}" in
    [Ff][Aa][Ll][Ss][Ee]) return 1 ;;
  esac
  return 0
}

# step_usage_value reads log lines on stdin and prints the key=value part of the
# last marker line. It returns 1 when no line is a marker. A marker line is
# `gm-ci-usage v=<digits>` followed by zero or more ` <key>=<digits>` fields,
# with an optional carriage return at the end.
step_usage_value() {
  local line value=""
  local -r pattern='^gm-ci-usage (v=[0-9]+( [a-z_]+=[0-9]+)*)'$'\r''?$'
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ $pattern ]]; then
      value="${BASH_REMATCH[1]}"
    fi
  done
  [[ -n "$value" ]] || return 1
  printf '%s\n' "$value"
}

# record_step_usage <pod name> stores the usage marker of the step container
# of the pod in build meta-data. It always returns 0.
record_step_usage() {
  local -r pod_name="$1"
  local logs value

  if ! logs="$(timeout "$step_usage_call_timeout_sec" \
      kubectl logs "pod/${pod_name}" --container step --tail=50 2>/dev/null)"; then
    echo "Step usage: cannot read the log of pod ${pod_name}"
    return 0
  fi
  if ! value="$(step_usage_value <<<"$logs")"; then
    echo "Step usage: no gm-ci-usage line in the log of pod ${pod_name}"
    return 0
  fi
  if ! timeout "$step_usage_call_timeout_sec" \
      buildkite-agent meta-data set "gm-ci-usage:${BUILDKITE_JOB_ID}" "$value" >/dev/null 2>&1; then
    echo "Step usage: cannot set meta-data gm-ci-usage:${BUILDKITE_JOB_ID}"
    return 0
  fi
  echo "Step usage: ${value}"
  return 0
}
