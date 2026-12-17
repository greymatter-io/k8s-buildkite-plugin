#!/bin/bash
#
# Pod startup phases.
#
# hooks/command sources this file. The hook reads the Job pod twice:
# save_pod_startup_snapshot reads it after the bootstrap init container ends,
# and print_pod_startup reads it again after the step ends. print_pod_startup
# then prints how long each startup phase took, so a slow start shows which
# phase used the time:
#
#   wait for node       pod created to the PodScheduled condition
#   sandbox             PodScheduled to the PodReadyToStartContainers condition
#                       (pod sandbox and network)
#   init containers     PodReadyToStartContainers to the Initialized condition
#                       (bootstrap checkout)
#   step start          Initialized to the start of the step container
#                       (image pull and container start)
#
# The kubelet sets PodReadyToStartContainers. The condition is GA in
# Kubernetes 1.37 and is on by default from 1.29. When the pod ends, the
# kubelet sets the condition to False, so only the first read has the time at
# which it became True. A phase whose start or end time is missing prints
# "n/a". The times have a resolution of one second. A failure prints one note
# line and returns 0, so it does not change the exit status of the job.

# The number of seconds that each kubectl call can take.
readonly pod_startup_call_timeout_sec=30

# The pod JSON that save_pod_startup_snapshot reads. It is empty when the read
# fails.
pod_startup_snapshot=""

# pod_startup_report reads one or more pod JSON documents of the same pod on
# stdin, oldest first, and prints the node name and one line for each startup
# phase. The time of a condition comes from the oldest document in which the
# condition is True. All other fields come from the newest document.
pod_startup_report() {
  jq -r -s '
    def t: if . == null then null else fromdateiso8601 end;
    def span($a; $b):
      if $a == null or $b == null then "n/a" else "\($b - $a)s" end;
    (map(.status.conditions // []) | add // []) as $conditions
    | def cond($type): $conditions
        | map(select(.type == $type and .status == "True"))
        | first | .lastTransitionTime? | t;
    last
    | (.metadata.creationTimestamp | t) as $created
    | cond("PodScheduled") as $scheduled
    | cond("PodReadyToStartContainers") as $sandbox
    | cond("Initialized") as $initialized
    | ((.status.containerStatuses // [])
        | map(select(.name == "step")) | first
        | (.state.running.startedAt? // .state.terminated.startedAt?) | t) as $started
    | "Node: \(.spec.nodeName // "n/a")",
      "  wait for node:   \(span($created; $scheduled))",
      "  sandbox:         \(span($scheduled; $sandbox))",
      "  init containers: \(span($sandbox; $initialized))",
      "  step start:      \(span($initialized; $started))",
      "  total:           \(span($created; $started))"
  '
}

# read_pod_json POD prints the JSON of POD. On failure it prints the first line
# of the kubectl error and returns 1.
read_pod_json() {
  local pod="$1" err_file rc=0
  err_file="$(mktemp)"
  timeout "$pod_startup_call_timeout_sec" \
    kubectl get pod "$pod" -o json 2>"$err_file" || rc=1
  if ((rc != 0)); then
    head -n 1 "$err_file"
  fi
  rm -f "$err_file"
  return "$rc"
}

# save_pod_startup_snapshot POD reads POD into pod_startup_snapshot. It prints
# nothing and returns 0 on every path.
save_pod_startup_snapshot() {
  pod_startup_snapshot="$(read_pod_json "$1")" || pod_startup_snapshot=""
  return 0
}

# print_pod_startup POD prints the startup phases of POD. It returns 0 on every
# path.
print_pod_startup() {
  local pod="$1" pod_json report
  echo "--- :kubernetes: Pod startup"
  if ! pod_json="$(read_pod_json "$pod")"; then
    echo "Pod startup: cannot read pod ${pod}: ${pod_json}"
    return 0
  fi
  if ! report="$(printf '%s\n%s\n' "$pod_startup_snapshot" "$pod_json" \
      | pod_startup_report 2>/dev/null)"; then
    echo "Pod startup: cannot read the conditions of pod ${pod}"
    return 0
  fi
  printf '%s\n' "$report"
  return 0
}
