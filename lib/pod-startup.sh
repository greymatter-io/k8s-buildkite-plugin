#!/bin/bash
#
# Pod startup phases.
#
# hooks/command sources this file. After the step ends, print_pod_startup reads
# the Job pod and prints how long each startup phase took, so a slow start shows
# which phase used the time:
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
# Kubernetes 1.37 and is on by default from 1.29. A phase whose start or end
# time is missing prints "n/a". The times have a resolution of one second.
# A failure prints one note line and returns 0, so it does not change the exit
# status of the job.

# The number of seconds that the kubectl call can take.
readonly pod_startup_call_timeout_sec=30

# pod_startup_report reads one pod as JSON on stdin and prints the node name and
# one line for each startup phase.
pod_startup_report() {
  jq -r '
    def t: if . == null then null else fromdateiso8601 end;
    def cond($type): (.status.conditions // [])
      | map(select(.type == $type and .status == "True"))
      | first | .lastTransitionTime? | t;
    def span($a; $b):
      if $a == null or $b == null then "n/a" else "\($b - $a)s" end;
    (.metadata.creationTimestamp | t) as $created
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

# print_pod_startup POD prints the startup phases of POD. It returns 0 on every
# path.
print_pod_startup() {
  local pod="$1" pod_json report err_file
  echo "--- :kubernetes: Pod startup"
  err_file="$(mktemp)"
  if ! pod_json="$(kubectl get pod "$pod" -o json \
      --request-timeout="${pod_startup_call_timeout_sec}s" 2>"$err_file")"; then
    echo "Pod startup: cannot read pod ${pod}: $(head -n 1 "$err_file")"
    rm -f "$err_file"
    return 0
  fi
  rm -f "$err_file"
  if ! report="$(pod_startup_report <<<"$pod_json" 2>/dev/null)"; then
    echo "Pod startup: cannot read the conditions of pod ${pod}"
    return 0
  fi
  printf '%s\n' "$report"
  return 0
}
