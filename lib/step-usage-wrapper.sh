# shellcheck shell=sh
#
# Step usage wrapper. POSIX sh.
#
# lib/job.jsonnet runs this script as the step container command when the step
# sets BUILDKITE_COMMAND and `record-step-usage` is not false:
#
#   /bin/sh -c <this script> gm-ci-usage <cgroup root> <proc cgroup file> <step command>
#
# The script runs the step command in a child `/bin/sh -c`, so a `trap`, `set -e`
# or `exec` in the step command applies to the child only. The script waits for
# the child and keeps its exit status. It then reads the cgroup of the step
# container and prints one marker line to stdout:
#
#   gm-ci-usage v=1 cpu_usec=<n> mem_peak_bytes=<n>
#
# A field that the script cannot read is not in the marker. The script exits
# with the exit status of the child. hooks/command reads the marker and stores
# it in build meta-data (lib/step-usage.sh).
#
# The child runs as an asynchronous command. POSIX gives it /dev/null as
# standard input, and SIGINT and SIGQUIT ignored. The step container has no
# standard input. The script forwards SIGTERM and SIGINT to the child as
# SIGTERM, because the child cannot receive SIGINT.

gm_ci_usage_root=$1
gm_ci_usage_proc=$2
gm_ci_usage_cmd=$3

gm_ci_usage_caught=0
gm_ci_usage_child=

# shellcheck disable=SC2329 # The TERM and INT trap calls this function.
gm_ci_usage_forward() {
  gm_ci_usage_caught=1
  if [ -n "$gm_ci_usage_child" ]; then
    kill -TERM "$gm_ci_usage_child" 2>/dev/null
  fi
}
trap gm_ci_usage_forward TERM INT

/bin/sh -c "$gm_ci_usage_cmd" &
gm_ci_usage_child=$!

# wait returns early with a status above 128 when a trapped signal arrives.
# After a signal, the loop waits again while the child process exists. When the
# shell has already reaped the child, a second wait returns the stored exit
# status, or 127 when the shell has already reported it.
while :; do
  gm_ci_usage_caught=0
  wait "$gm_ci_usage_child"
  gm_ci_usage_status=$?
  if [ "$gm_ci_usage_caught" -eq 0 ]; then
    break
  fi
  if kill -0 "$gm_ci_usage_child" 2>/dev/null; then
    continue
  fi
  wait "$gm_ci_usage_child"
  gm_ci_usage_again=$?
  if [ "$gm_ci_usage_again" -ne 127 ]; then
    gm_ci_usage_status=$gm_ci_usage_again
  fi
  break
done

# gm_ci_usage_cgroup_path <proc cgroup file> prints the cgroup v2 path from the
# `0::<path>` line, with a final `/runtime` removed. Podman with
# `cgroups = "split"` moves its caller into `<container cgroup>/runtime`.
gm_ci_usage_cgroup_path() {
  while IFS= read -r gm_ci_usage_line; do
    case $gm_ci_usage_line in
      0::*)
        gm_ci_usage_path=${gm_ci_usage_line#0::}
        gm_ci_usage_path=${gm_ci_usage_path%/}
        case $gm_ci_usage_path in
          */runtime) gm_ci_usage_path=${gm_ci_usage_path%/runtime} ;;
        esac
        printf '%s\n' "$gm_ci_usage_path"
        return 0
        ;;
    esac
  done < "$1"
  return 1
}

# gm_ci_usage_cpu <cpu.stat> prints the usage_usec value.
gm_ci_usage_cpu() {
  while read -r gm_ci_usage_key gm_ci_usage_value; do
    if [ "$gm_ci_usage_key" = usage_usec ]; then
      printf '%s\n' "$gm_ci_usage_value"
      return 0
    fi
  done < "$1"
  return 1
}

# gm_ci_usage_first <file> prints the first line of the file.
gm_ci_usage_first() {
  IFS= read -r gm_ci_usage_value < "$1" || return 1
  printf '%s\n' "$gm_ci_usage_value"
}

# gm_ci_usage_number <value> prints the value when it is a non-empty string of
# digits, and nothing otherwise.
gm_ci_usage_number() {
  case $1 in
    '' | *[!0-9]*) ;;
    *) printf '%s' "$1" ;;
  esac
}

# Each read runs in a command substitution, so a failed redirection ends the
# subshell and not this script.
gm_ci_usage_marker='gm-ci-usage v=1'
gm_ci_usage_dir=
if gm_ci_usage_path=$(gm_ci_usage_cgroup_path "$gm_ci_usage_proc" 2>/dev/null); then
  gm_ci_usage_dir=$gm_ci_usage_root$gm_ci_usage_path
fi
if [ -n "$gm_ci_usage_dir" ]; then
  gm_ci_usage_cpu_usec=$(gm_ci_usage_number "$(gm_ci_usage_cpu "$gm_ci_usage_dir/cpu.stat" 2>/dev/null)")
  if [ -n "$gm_ci_usage_cpu_usec" ]; then
    gm_ci_usage_marker="$gm_ci_usage_marker cpu_usec=$gm_ci_usage_cpu_usec"
  fi
  gm_ci_usage_mem_peak=$(gm_ci_usage_number "$(gm_ci_usage_first "$gm_ci_usage_dir/memory.peak" 2>/dev/null)")
  if [ -n "$gm_ci_usage_mem_peak" ]; then
    gm_ci_usage_marker="$gm_ci_usage_marker mem_peak_bytes=$gm_ci_usage_mem_peak"
  fi
fi

# The marker starts on a new line, so step output that does not end with a
# newline does not share a line with it.
printf '\n%s\n' "$gm_ci_usage_marker"

exit "$gm_ci_usage_status"
