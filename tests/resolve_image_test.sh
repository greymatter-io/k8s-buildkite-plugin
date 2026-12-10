#!/bin/bash
#
# Tests for lib/resolve-image.sh.
#
# Run: bash tests/resolve_image_test.sh
#
# Each test runs in its own subshell. Most tests put stub timeout, curl,
# kubectl, and buildkite-agent scripts first on PATH. The stubs record their
# arguments and stdin to files in STUB_DIR and print the output that the
# STUB_* variables select. The curl stub also records the arguments and stdin
# of call <n> in curl.<n>.args and curl.<n>.stdin. It answers a request to the
# GHCR token endpoint from the STUB_TOKEN_* variables and any other request
# from the STUB_CURL_* variables. The script prints PASS or FAIL for each test
# and exits 1 when a test fails.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/lib/resolve-image.sh"

# hex64 <character> prints <character> 64 times.
hex64() {
  local out="" i
  for ((i = 0; i < 64; i++)); do
    out+="$1"
  done
  printf '%s' "$out"
}

# The pull secret holds a Basic credential for ghcr.io and another Basic
# credential for a Nexus host. no_ghcr_secret_b64 has only the Nexus entry.
nexus_password="s3cret-pass"
nexus_auth_value="$(printf '%s' "ci-user:${nexus_password}" | base64 | tr -d '\n')"
ghcr_password="ghcr-read-token"
ghcr_auth_value="$(printf '%s' "ghcr-user:${ghcr_password}" | base64 | tr -d '\n')"
nexus_auths="\"base-oci.download.greymatter.io\":{\"auth\":\"${nexus_auth_value}\"}"
secret_json="{\"auths\":{${nexus_auths},\"ghcr.io\":{\"auth\":\"${ghcr_auth_value}\"}}}"
secret_b64="$(printf '%s' "$secret_json" | base64 | tr -d '\n')"
no_ghcr_secret_b64="$(printf '%s' "{\"auths\":{${nexus_auths}}}" | base64 | tr -d '\n')"

# The token that the GHCR token endpoint stub returns. It uses every
# punctuation character of the b64token grammar.
ghcr_token="djE6Z3JleW1hdHRlci1pby9idWlsZGVy.x_y~z+a/b-c=="

ghcr_ref="ghcr.io/greymatter-io/builder:safelogic"
ghcr_key="k8s-image-digest-04e3be6c47c29c18e4896b862913aeda"
ghcr_nested_ref="ghcr.io/greymatter-io/ci/builder"
ghcr_nested_key="k8s-image-digest-133b4c74d348df658aa4569586f23f90"
ghcr_token_request="https://ghcr.io/token?service=ghcr.io&scope=repository:greymatter-io/builder:pull"
nexus_ref="base-oci.download.greymatter.io/builder:safelogic"
manifest_accept="Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"
digest_1="sha256:$(hex64 1)"
digest_2="sha256:$(hex64 2)"
digest_3="sha256:$(hex64 3)"
ok_response="HTTP/1.1 200 OK\r\nContent-Type: application/vnd.oci.image.index.v1+json\r\nDocker-Content-Digest: ${digest_1}\r\nContent-Length: 1234\r\n\r\n"

fails=0

# expect_eq <description> <want> <got>
expect_eq() {
  if [[ "$2" != "$3" ]]; then
    printf '    %s: want %q, got %q\n' "$1" "$2" "$3"
    fails=$((fails + 1))
  fi
}

# expect_contains <description> <text> <file> checks that <file> contains
# <text> as a substring.
expect_contains() {
  if ! grep -qF -- "$2" "$3" 2>/dev/null; then
    printf '    %s: %q not found in %s\n' "$1" "$2" "${3##*/}"
    fails=$((fails + 1))
  fi
}

# expect_line <description> <line> <file> checks that <file> has a line equal
# to <line>.
expect_line() {
  if ! grep -qxF -- "$2" "$3" 2>/dev/null; then
    printf '    %s: line %q not found in %s\n' "$1" "$2" "${3##*/}"
    fails=$((fails + 1))
  fi
}

# expect_no_line <description> <line> <file> checks that <file> has no line
# equal to <line>. A missing file passes.
expect_no_line() {
  if grep -qxF -- "$2" "$3" 2>/dev/null; then
    printf '    %s: line %q found in %s\n' "$1" "$2" "${3##*/}"
    fails=$((fails + 1))
  fi
}

# expect_not_contains <description> <text> <file> checks that <file> does not
# contain <text>. A missing file passes.
expect_not_contains() {
  if grep -qF -- "$2" "$3" 2>/dev/null; then
    printf '    %s: %q found in %s\n' "$1" "$2" "${3##*/}"
    fails=$((fails + 1))
  fi
}

# expect_absent <description> <file> checks that a stub did not write <file>.
expect_absent() {
  if [[ -e "$2" ]]; then
    printf '    %s: %s exists\n' "$1" "${2##*/}"
    fails=$((fails + 1))
  fi
}

# line_count <file> prints the number of lines in <file>, or 0 when the file
# does not exist.
line_count() {
  local n=0
  if [[ -e "$1" ]]; then
    while IFS= read -r _; do
      n=$((n + 1))
    done <"$1"
  fi
  printf '%s' "$n"
}

# warning_count <file> prints the number of lines in <file> that start with
# "Warning:".
warning_count() {
  local n=0 line
  if [[ -e "$1" ]]; then
    while IFS= read -r line; do
      if [[ "$line" == Warning:* ]]; then
        n=$((n + 1))
      fi
    done <"$1"
  fi
  printf '%s' "$n"
}

# make_scratch makes STUB_DIR with no stubs. An EXIT trap removes STUB_DIR when
# the test subshell exits.
make_scratch() {
  STUB_DIR="$(mktemp -d)"
  export STUB_DIR
  trap 'rm -rf "${STUB_DIR}"' EXIT
}

# setup_stubs makes STUB_DIR, writes the stubs into STUB_DIR/bin, and puts that
# directory first on PATH.
setup_stubs() {
  make_scratch
  mkdir "${STUB_DIR}/bin"

  cat >"${STUB_DIR}/bin/timeout" <<'EOF'
#!/bin/bash
printf '%s\n' "$1" >>"${STUB_DIR}/timeout.args"
shift
exec "$@"
EOF

  # A request to the GHCR token endpoint prints STUB_TOKEN_BODY and then the -w
  # format, with %{http_code} replaced by STUB_TOKEN_STATUS and its backslash
  # escapes expanded, as curl does.
  cat >"${STUB_DIR}/bin/curl" <<'EOF'
#!/bin/bash
echo call >>"${STUB_DIR}/curl.calls"
n=0
while IFS= read -r _; do
  n=$((n + 1))
done <"${STUB_DIR}/curl.calls"
printf '%s\n' "$@" >"${STUB_DIR}/curl.${n}.args"
cat "${STUB_DIR}/curl.${n}.args" >>"${STUB_DIR}/curl.args"
cat >"${STUB_DIR}/curl.${n}.stdin"
cat "${STUB_DIR}/curl.${n}.stdin" >>"${STUB_DIR}/curl.stdin"

token_request="" write_out="" prev=""
for arg in "$@"; do
  if [[ "$arg" == "https://ghcr.io/token?"* ]]; then
    token_request=1
  fi
  if [[ "$prev" == "-w" ]]; then
    write_out="$arg"
  fi
  prev="$arg"
done

if [[ -n "$token_request" ]]; then
  if [[ -n "${STUB_TOKEN_CURL_EXIT:-}" ]]; then
    echo "curl: (${STUB_TOKEN_CURL_EXIT}) stub failure" >&2
    exit "${STUB_TOKEN_CURL_EXIT}"
  fi
  code_variable='%{http_code}'
  printf '%s' "${STUB_TOKEN_BODY:-}"
  printf '%b' "${write_out//"$code_variable"/${STUB_TOKEN_STATUS:-200}}"
  exit 0
fi

if [[ -n "${STUB_CURL_EXIT:-}" ]]; then
  echo "curl: (${STUB_CURL_EXIT}) stub failure" >&2
  exit "${STUB_CURL_EXIT}"
fi
printf '%b' "${STUB_CURL_RESPONSE:-}"
EOF

  cat >"${STUB_DIR}/bin/kubectl" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" >>"${STUB_DIR}/kubectl.args"
if [[ -n "${STUB_KUBECTL_EXIT:-}" ]]; then
  echo 'Error from server (NotFound): secrets "nexus-agent-pull-secret" not found' >&2
  exit "${STUB_KUBECTL_EXIT}"
fi
printf '%s' "${STUB_KUBECTL_OUTPUT:-}"
EOF

  cat >"${STUB_DIR}/bin/buildkite-agent" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"${STUB_DIR}/buildkite-agent.args"
case "${1:-} ${2:-}" in
  "meta-data exists") exit "${STUB_EXISTS_EXIT:-100}" ;;
  "meta-data get")
    printf '%s' "${STUB_GET_OUTPUT:-}"
    exit "${STUB_GET_EXIT:-0}"
    ;;
  "meta-data set") exit "${STUB_SET_EXIT:-0}" ;;
esac
exit 1
EOF

  chmod +x "${STUB_DIR}"/bin/*
  export PATH="${STUB_DIR}/bin:${PATH}"
  reset_stubs
}

# reset_stubs removes the stub records and sets the default stub behavior: a
# meta-data miss, the pull secret, a 200 token response with ghcr_token, and a
# 200 manifest response.
reset_stubs() {
  rm -f "${STUB_DIR}"/*.args "${STUB_DIR}"/*.stdin "${STUB_DIR}"/*.calls "${STUB_DIR}"/*.err
  unset STUB_CURL_EXIT STUB_KUBECTL_EXIT STUB_GET_OUTPUT STUB_GET_EXIT STUB_SET_EXIT STUB_TOKEN_CURL_EXIT
  unset BUILDKITE_PLUGIN_K8S_IMAGE_RESOLVE_TIMEOUT_SEC
  export STUB_EXISTS_EXIT=100
  export STUB_KUBECTL_OUTPUT="$secret_b64"
  export STUB_TOKEN_STATUS=200
  export STUB_TOKEN_BODY="{\"token\":\"${ghcr_token}\",\"expires_in\":300}"
  export STUB_CURL_RESPONSE="$ok_response"
}

test_ghcr_host() {
  local host
  is_ghcr_host ghcr.io
  expect_eq "is_ghcr_host ghcr.io" 0 "$?"
  for host in ghcr.io:443 ghcr.io.evil.com xghcr.io pkg.ghcr.io GHCR.IO quay.io docker.io \
    base-oci.download.greymatter.io pipeline-oci.download.greymatter.io download.greymatter.io:8446 ""; do
    is_ghcr_host "$host"
    expect_eq "is_ghcr_host ${host}" 1 "$?"
  done
  ((fails == 0))
}

test_split() {
  local out rc
  out="$(split_image_ref "$ghcr_ref")"
  rc=$?
  expect_eq "rc for ${ghcr_ref}" 0 "$rc"
  expect_eq "split ${ghcr_ref}" "ghcr.io greymatter-io/builder safelogic" "$out"

  out="$(split_image_ref "$ghcr_nested_ref")"
  expect_eq "split with no tag" "ghcr.io greymatter-io/ci/builder latest" "$out"

  out="$(split_image_ref ghcr.io/team/app:1.2.3-rc.1)"
  expect_eq "split with a tag with - and ." "ghcr.io team/app 1.2.3-rc.1" "$out"

  out="$(split_image_ref registry.example.com:5000/team/app:1.2)"
  expect_eq "split with a port" "registry.example.com:5000 team/app 1.2" "$out"

  out="$(split_image_ref "${ghcr_ref}@sha256:abc")"
  rc=$?
  expect_eq "rc for a digest reference" 1 "$rc"
  expect_eq "output for a digest reference" "" "$out"

  out="$(split_image_ref builder)"
  rc=$?
  expect_eq "rc for a reference with no host" 1 "$rc"
  ((fails == 0))
}

test_metadata_key() {
  expect_eq "key for ${ghcr_ref}" "$ghcr_key" "$(metadata_key_for "$ghcr_ref")"
  expect_eq "key for ${ghcr_nested_ref}" "$ghcr_nested_key" "$(metadata_key_for "$ghcr_nested_ref")"
  ((fails == 0))
}

# parse_case <description> <want exit code> <want output> <want warning> <response>
# runs parse_manifest_head_digest on <response>, with printf %b escapes, and
# checks the exit code, the output, and the stderr text.
parse_case() {
  local out rc err
  out="$(printf '%b' "$5" | parse_manifest_head_digest "$ghcr_ref" 2>"${STUB_DIR}/parse.err")"
  rc=$?
  err="$(<"${STUB_DIR}/parse.err")"
  expect_eq "$1: rc" "$2" "$rc"
  expect_eq "$1: output" "$3" "$out"
  expect_eq "$1: stderr" "$4" "$err"
}

test_parse_manifest_head() {
  make_scratch
  local prefix="Warning: step image ${ghcr_ref}:"

  parse_case "HTTP/2 lowercase with CRLF" 0 "$digest_1" "" \
    "HTTP/2 200\r\ncontent-type: application/vnd.oci.image.index.v1+json\r\ndocker-content-digest: ${digest_1}\r\ncontent-length: 1234\r\n\r\n"
  parse_case "HTTP/1.1 mixed case" 0 "$digest_1" "" "$ok_response"
  parse_case "proxy CONNECT response first" 0 "$digest_2" "" \
    "HTTP/1.1 200 Connection established\r\n\r\nHTTP/2 200\r\ndocker-content-digest: ${digest_2}\r\n\r\n"
  parse_case "two equal digest headers" 0 "$digest_1" "" \
    "HTTP/2 200\r\ndocker-content-digest: ${digest_1}\r\ndocker-content-digest: ${digest_1}\r\n\r\n"
  parse_case "two different digest headers" 1 "" \
    "${prefix} manifest HEAD response has two different Docker-Content-Digest values" \
    "HTTP/2 200\r\ndocker-content-digest: ${digest_1}\r\ndocker-content-digest: ${digest_2}\r\n\r\n"
  parse_case "3xx" 1 "" "${prefix} manifest HEAD returned HTTP 307" \
    "HTTP/1.1 307 Temporary Redirect\r\nLocation: https://example.com/\r\nDocker-Content-Digest: ${digest_1}\r\n\r\n"
  parse_case "200 with no digest" 1 "" "${prefix} manifest HEAD response has no valid Docker-Content-Digest" \
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n"
  parse_case "uppercase hex digest" 1 "" \
    "${prefix} manifest HEAD response has no valid Docker-Content-Digest: sha256:$(hex64 A)" \
    "HTTP/2 200\r\ndocker-content-digest: sha256:$(hex64 A)\r\n\r\n"
  parse_case "no status line" 1 "" "${prefix} manifest HEAD response has no HTTP status line" ""
  ((fails == 0))
}

# expect_metadata <description> <line>... checks that the buildkite-agent stub
# received exactly the given commands, in order.
expect_metadata() {
  local description="$1" want got=""
  shift
  want="$(printf '%s\n' "$@")"
  if [[ -e "${STUB_DIR}/buildkite-agent.args" ]]; then
    got="$(<"${STUB_DIR}/buildkite-agent.args")"
  fi
  expect_eq "${description}: buildkite-agent calls" "${want%$'\n'}" "$got"
}

# resolve_step_image sends a token request with the Basic credential of the
# ghcr.io entry, then a manifest HEAD request with the Bearer token, and stores
# the digest.
test_resolves_and_stores() {
  setup_stubs
  local out rc digest_a

  out="$(resolve_step_image "$ghcr_ref" 2>"${STUB_DIR}/resolve.err")"
  rc=$?
  expect_eq "rc" 0 "$rc"
  expect_eq "output" "ghcr.io/greymatter-io/builder@${digest_1}" "$out"
  expect_eq "curl calls" 2 "$(line_count "${STUB_DIR}/curl.calls")"
  expect_line "pull secret" "nexus-agent-pull-secret" "${STUB_DIR}/kubectl.args"
  expect_line "kubectl time limit" "10" "${STUB_DIR}/timeout.args"
  expect_metadata "buildkite-agent calls" "meta-data exists ${ghcr_key}" "meta-data set ${ghcr_key} ${digest_1}"
  expect_line "resolved log line" "Step image ${ghcr_ref} resolved to ${digest_1}" "${STUB_DIR}/resolve.err"
  expect_eq "warnings" 0 "$(warning_count "${STUB_DIR}/resolve.err")"

  # Call 1 is the token request: a GET with the service and scope parameters,
  # the time limit, and the Basic credential of the ghcr.io entry on stdin.
  expect_line "token: URL" "$ghcr_token_request" "${STUB_DIR}/curl.1.args"
  expect_no_line "token: GET, not HEAD" "-I" "${STUB_DIR}/curl.1.args"
  expect_line "token: time limit" "--max-time" "${STUB_DIR}/curl.1.args"
  expect_line "token: time limit value" "10" "${STUB_DIR}/curl.1.args"
  expect_line "token: config on stdin" "-" "${STUB_DIR}/curl.1.args"
  expect_line "token: Basic credential on stdin" \
    "header = \"Authorization: Basic ${ghcr_auth_value}\"" "${STUB_DIR}/curl.1.stdin"
  expect_not_contains "token: no Bearer token" "Bearer" "${STUB_DIR}/curl.1.stdin"

  # Call 2 is the manifest HEAD request with the Bearer token on stdin and the
  # Accept header for image indexes and manifests.
  expect_line "HEAD: request" "-I" "${STUB_DIR}/curl.2.args"
  expect_line "HEAD: manifest URL" "https://ghcr.io/v2/greymatter-io/builder/manifests/safelogic" \
    "${STUB_DIR}/curl.2.args"
  expect_line "HEAD: Accept header" "$manifest_accept" "${STUB_DIR}/curl.2.args"
  expect_line "HEAD: time limit value" "10" "${STUB_DIR}/curl.2.args"
  expect_line "HEAD: config on stdin" "-" "${STUB_DIR}/curl.2.args"
  expect_line "HEAD: Bearer token on stdin" \
    "header = \"Authorization: Bearer ${ghcr_token}\"" "${STUB_DIR}/curl.2.stdin"
  expect_not_contains "HEAD: no Basic credential" "Basic" "${STUB_DIR}/curl.2.stdin"

  # No credential is on a curl command line, and the Nexus entry of the secret
  # is not sent.
  expect_not_contains "GHCR credential in curl arguments" "$ghcr_auth_value" "${STUB_DIR}/curl.args"
  expect_not_contains "token in curl arguments" "$ghcr_token" "${STUB_DIR}/curl.args"
  expect_not_contains "Nexus credential sent to GHCR" "$nexus_auth_value" "${STUB_DIR}/curl.stdin"

  # A repository with two path components and no tag gets the tag "latest", and
  # the token scope names the whole repository. resolve_step_image accepts an
  # HTTP/2 response with a lowercase header name.
  reset_stubs
  digest_a="sha256:$(hex64 a)"
  export STUB_CURL_RESPONSE="HTTP/2 200\r\ncontent-type: application/vnd.oci.image.index.v1+json\r\ndocker-content-digest: ${digest_a}\r\n\r\n"
  out="$(resolve_step_image "$ghcr_nested_ref" 2>/dev/null)"
  rc=$?
  expect_eq "nested rc" 0 "$rc"
  expect_eq "nested output" "ghcr.io/greymatter-io/ci/builder@${digest_a}" "$out"
  expect_line "nested token URL" \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:greymatter-io/ci/builder:pull" \
    "${STUB_DIR}/curl.1.args"
  expect_line "nested manifest URL" "https://ghcr.io/v2/greymatter-io/ci/builder/manifests/latest" \
    "${STUB_DIR}/curl.2.args"
  expect_line "nested meta-data set" "meta-data set ${ghcr_nested_key} ${digest_a}" \
    "${STUB_DIR}/buildkite-agent.args"

  # BUILDKITE_PLUGIN_K8S_IMAGE_RESOLVE_TIMEOUT_SEC sets the time limit of every
  # call.
  reset_stubs
  export BUILDKITE_PLUGIN_K8S_IMAGE_RESOLVE_TIMEOUT_SEC=3
  out="$(resolve_step_image "$ghcr_ref" 2>/dev/null)"
  expect_eq "custom time limit: output" "ghcr.io/greymatter-io/builder@${digest_1}" "$out"
  expect_line "custom time limit: kubectl" "3" "${STUB_DIR}/timeout.args"
  expect_line "custom time limit: token request" "3" "${STUB_DIR}/curl.1.args"
  expect_line "custom time limit: HEAD request" "3" "${STUB_DIR}/curl.2.args"
  expect_no_line "custom time limit: no default on token request" "10" "${STUB_DIR}/curl.1.args"
  ((fails == 0))
}

# A later job reads the digest from build meta-data. It sends no token request
# and no manifest request.
test_uses_metadata() {
  setup_stubs
  local out rc
  export STUB_EXISTS_EXIT=0
  export STUB_GET_OUTPUT="$digest_2"

  out="$(resolve_step_image "$ghcr_ref" 2>"${STUB_DIR}/resolve.err")"
  rc=$?
  expect_eq "rc" 0 "$rc"
  expect_eq "output" "ghcr.io/greymatter-io/builder@${digest_2}" "$out"
  expect_metadata "meta-data" "meta-data exists ${ghcr_key}" "meta-data get ${ghcr_key}"
  expect_absent "curl calls" "${STUB_DIR}/curl.calls"
  expect_absent "kubectl calls" "${STUB_DIR}/kubectl.args"
  expect_absent "timeout calls" "${STUB_DIR}/timeout.args"
  expect_line "meta-data log line" "Step image ${ghcr_ref} from build meta-data: ${digest_2}" "${STUB_DIR}/resolve.err"
  expect_eq "warnings" 0 "$(warning_count "${STUB_DIR}/resolve.err")"
  ((fails == 0))
}

# expect_fallback <description> <cause> [<ref>] checks that resolve_step_image
# prints nothing to stdout, returns 1, and prints exactly one warning line to
# stderr, which is "Warning: step image <ref>: <cause>".
expect_fallback() {
  local ref="${3:-$ghcr_ref}" out rc
  out="$(resolve_step_image "$ref" 2>"${STUB_DIR}/resolve.err")"
  rc=$?
  expect_eq "$1: rc" 1 "$rc"
  expect_eq "$1: output" "" "$out"
  expect_line "$1: cause line" "Warning: step image ${ref}: $2" "${STUB_DIR}/resolve.err"
  expect_eq "$1: warning lines" 1 "$(warning_count "${STUB_DIR}/resolve.err")"
}

# expect_requests <description> <count> checks the number of curl calls. Each
# call is a GHCR token request or a manifest request.
expect_requests() {
  expect_eq "$1: curl calls" "$2" "$(line_count "${STUB_DIR}/curl.calls")"
}

# Each failure makes resolve_step_image fall back with one warning line that
# names the cause. No failure stores meta-data.
test_fallback_on_error() {
  setup_stubs
  local got exists_line="meta-data exists ${ghcr_key}"
  local set_line="meta-data set ${ghcr_key} ${digest_1}"

  export STUB_KUBECTL_OUTPUT="$no_ghcr_secret_b64"
  expect_fallback "no ghcr.io entry" "no credentials for ghcr.io in nexus-agent-pull-secret"
  expect_requests "no ghcr.io entry" 0
  expect_metadata "no ghcr.io entry" "$exists_line"

  reset_stubs
  export STUB_KUBECTL_EXIT=1
  expect_fallback "missing pull secret" "kubectl get secret nexus-agent-pull-secret exited 1"
  expect_requests "missing pull secret" 0
  expect_metadata "missing pull secret" "$exists_line"

  reset_stubs
  export STUB_KUBECTL_OUTPUT
  STUB_KUBECTL_OUTPUT="$(printf '%s' "not json" | base64 | tr -d '\n')"
  expect_fallback "pull secret not JSON" "nexus-agent-pull-secret .dockerconfigjson is not valid JSON"
  expect_requests "pull secret not JSON" 0

  reset_stubs
  export STUB_TOKEN_STATUS=401 STUB_TOKEN_BODY='{"errors":[{"code":"UNAUTHORIZED","message":"authentication required"}]}'
  expect_fallback "token 401" "GHCR token request returned HTTP 401"
  expect_requests "token 401" 1
  expect_metadata "token 401" "$exists_line"

  reset_stubs
  export STUB_TOKEN_STATUS=403 STUB_TOKEN_BODY='{"errors":[{"code":"DENIED","message":"denied"}]}'
  expect_fallback "token 403" "GHCR token request returned HTTP 403"
  expect_requests "token 403" 1

  reset_stubs
  export STUB_TOKEN_CURL_EXIT=28
  expect_fallback "token timeout" "GHCR token request: curl exited 28"
  expect_requests "token timeout" 1
  expect_metadata "token timeout" "$exists_line"
  expect_line "token timeout: curl error line" "curl: (28) stub failure" "${STUB_DIR}/resolve.err"

  reset_stubs
  export STUB_TOKEN_BODY="<html>not json</html>"
  expect_fallback "token body not JSON" "GHCR token response is not valid JSON"
  expect_requests "token body not JSON" 1

  reset_stubs
  export STUB_TOKEN_BODY='{"expires_in":300}'
  expect_fallback "no token in body" "GHCR token response has no valid token"
  expect_requests "no token in body" 1
  expect_metadata "no token in body" "$exists_line"

  reset_stubs
  export STUB_TOKEN_BODY=""
  expect_fallback "empty token body" "GHCR token response has no valid token"
  expect_requests "empty token body" 1

  reset_stubs
  export STUB_TOKEN_BODY='["not", "an", "object"]'
  expect_fallback "token body not an object" "GHCR token response has no valid token"
  expect_requests "token body not an object" 1

  # A token with a quote would break the curl config line, so the HEAD request
  # is not sent.
  reset_stubs
  export STUB_TOKEN_BODY='{"token":"abc\" -o /tmp/x"}'
  expect_fallback "token with a quote" "GHCR token response has no valid token"
  expect_requests "token with a quote" 1

  reset_stubs
  export STUB_CURL_RESPONSE="HTTP/2 401\r\nwww-authenticate: Bearer realm=\"https://ghcr.io/token\",service=\"ghcr.io\",scope=\"repository:greymatter-io/builder:pull\"\r\n\r\n"
  expect_fallback "manifest 401" "manifest HEAD returned HTTP 401"
  expect_requests "manifest 401" 2
  expect_metadata "manifest 401" "$exists_line"

  reset_stubs
  export STUB_CURL_RESPONSE="HTTP/2 404\r\ncontent-type: application/json\r\n\r\n"
  expect_fallback "manifest 404" "manifest HEAD returned HTTP 404"
  expect_requests "manifest 404" 2

  reset_stubs
  export STUB_CURL_RESPONSE="HTTP/1.1 503 Service Unavailable\r\nDocker-Content-Digest: ${digest_1}\r\n\r\n"
  expect_fallback "manifest 503" "manifest HEAD returned HTTP 503"
  expect_requests "manifest 503" 2

  reset_stubs
  export STUB_CURL_RESPONSE="HTTP/2 200\r\ncontent-type: application/vnd.oci.image.index.v1+json\r\n\r\n"
  expect_fallback "missing digest header" "manifest HEAD response has no valid Docker-Content-Digest"
  expect_requests "missing digest header" 2
  expect_metadata "missing digest header" "$exists_line"

  reset_stubs
  export STUB_CURL_EXIT=28
  expect_fallback "manifest timeout" "manifest HEAD: curl exited 28"
  expect_requests "manifest timeout" 2
  expect_line "manifest timeout: curl error line" "curl: (28) stub failure" "${STUB_DIR}/resolve.err"

  reset_stubs
  export STUB_EXISTS_EXIT=1
  expect_fallback "meta-data exists error" "meta-data exists for ${ghcr_key} exited 1"
  expect_requests "meta-data exists error" 0
  expect_absent "meta-data exists error: kubectl calls" "${STUB_DIR}/kubectl.args"
  expect_metadata "meta-data exists error" "$exists_line"

  reset_stubs
  export STUB_EXISTS_EXIT=0 STUB_GET_EXIT=1
  expect_fallback "meta-data get error" "meta-data get for ${ghcr_key} exited 1"
  expect_requests "meta-data get error" 0
  expect_metadata "meta-data get error" "$exists_line" "meta-data get ${ghcr_key}"

  reset_stubs
  export STUB_EXISTS_EXIT=0 STUB_GET_OUTPUT="latest"
  expect_fallback "meta-data value not a digest" "meta-data value for ${ghcr_key} is not a digest: latest"
  expect_requests "meta-data value not a digest" 0
  expect_metadata "meta-data value not a digest" "$exists_line" "meta-data get ${ghcr_key}"

  reset_stubs
  export STUB_SET_EXIT=1
  expect_fallback "meta-data set error" "meta-data set for ${ghcr_key} exited 1"
  expect_requests "meta-data set error" 2
  expect_metadata "meta-data set error" "$exists_line" "$set_line"

  reset_stubs
  export BUILDKITE_PLUGIN_K8S_IMAGE_RESOLVE_TIMEOUT_SEC=abc
  expect_fallback "time limit not an integer" \
    "BUILDKITE_PLUGIN_K8S_IMAGE_RESOLVE_TIMEOUT_SEC is not a positive integer: abc"
  expect_requests "time limit not an integer" 0
  expect_absent "time limit not an integer: kubectl calls" "${STUB_DIR}/kubectl.args"
  expect_metadata "time limit not an integer" "$exists_line"

  reset_stubs
  expect_fallback "digest reference" \
    "the reference has a digest or is not <host>/<repository>[:<tag>]" "${ghcr_ref}@${digest_1}"
  expect_absent "digest reference: buildkite-agent calls" "${STUB_DIR}/buildkite-agent.args"

  # resolve_step_image checks the host itself. apply_step_image_resolution does
  # not call it for these hosts.
  reset_stubs
  expect_fallback "Nexus host" "host base-oci.download.greymatter.io is not ghcr.io" "$nexus_ref"
  expect_absent "Nexus host: buildkite-agent calls" "${STUB_DIR}/buildkite-agent.args"
  expect_absent "Nexus host: kubectl calls" "${STUB_DIR}/kubectl.args"
  expect_requests "Nexus host" 0

  reset_stubs
  expect_fallback "ghcr.io with a port" "host ghcr.io:443 is not ghcr.io" \
    "ghcr.io:443/greymatter-io/builder:safelogic"
  expect_absent "ghcr.io with a port: buildkite-agent calls" "${STUB_DIR}/buildkite-agent.args"
  expect_requests "ghcr.io with a port" 0

  # Under `set -euo pipefail`, apply_step_image_resolution with the real
  # resolve_step_image returns 0 after a failed token request. The caller
  # continues, and the step keeps the tag.
  reset_stubs
  export STUB_TOKEN_STATUS=403
  got="$(apply_case true "$ghcr_ref")"
  expect_eq "apply after token 403" "${ghcr_ref}|true|0" "$got"
  expect_line "apply after token 403: cause line" \
    "Warning: step image ${ghcr_ref}: GHCR token request returned HTTP 403" "${STUB_DIR}/apply.err"
  expect_line "apply after token 403: summary line" \
    "Warning: using the tag because step image resolution failed for ${ghcr_ref}" "${STUB_DIR}/apply.err"
  expect_eq "apply after token 403: stderr lines" 2 "$(line_count "${STUB_DIR}/apply.err")"

  reset_stubs
  export STUB_CURL_RESPONSE="HTTP/1.1 503 Service Unavailable\r\n\r\n"
  got="$(apply_case true "$ghcr_ref")"
  expect_eq "apply after 503" "${ghcr_ref}|true|0" "$got"
  expect_requests "apply after 503" 2
  expect_line "apply after 503: cause line" \
    "Warning: step image ${ghcr_ref}: manifest HEAD returned HTTP 503" "${STUB_DIR}/apply.err"
  expect_eq "apply after 503: stderr lines" 2 "$(line_count "${STUB_DIR}/apply.err")"
  ((fails == 0))
}

# apply_step_image_resolution with the real resolve_step_image leaves an image
# that is not on ghcr.io unchanged. It makes no timeout, kubectl, curl, or
# buildkite-agent call and logs nothing. lib/job.jsonnet then sets the pull
# policy from the unchanged `always-pull` value.
test_other_hosts_unchanged() {
  setup_stubs
  local image got

  for image in "$nexus_ref" \
    "pipeline-oci.download.greymatter.io/proxy-build-ci" \
    "download.greymatter.io:8446/team/app:1.2.3-rc.1" \
    "quay.io/greymatter/builder:safelogic" \
    "ghcr.io:443/greymatter-io/builder:safelogic" \
    "alpine:3"; do
    reset_stubs
    got="$(apply_case true "$image")"
    expect_eq "${image}: always-pull true" "${image}|true|0" "$got"
    expect_eq "${image}: stderr lines" 0 "$(line_count "${STUB_DIR}/apply.err")"
    expect_absent "${image}: timeout calls" "${STUB_DIR}/timeout.args"
    expect_absent "${image}: kubectl calls" "${STUB_DIR}/kubectl.args"
    expect_absent "${image}: curl calls" "${STUB_DIR}/curl.calls"
    expect_absent "${image}: buildkite-agent calls" "${STUB_DIR}/buildkite-agent.args"
  done

  reset_stubs
  got="$(apply_case false "$nexus_ref")"
  expect_eq "Nexus image, always-pull false" "${nexus_ref}|false|0" "$got"
  expect_eq "Nexus image, always-pull false: stderr lines" 0 "$(line_count "${STUB_DIR}/apply.err")"
  expect_absent "Nexus image, always-pull false: curl calls" "${STUB_DIR}/curl.calls"
  ((fails == 0))
}

test_no_credentials_leak() {
  setup_stubs
  local opts

  # Neither the Basic credential nor the Bearer token reaches the trace or a
  # curl command line.
  (
    set -x
    resolve_step_image "$ghcr_ref"
  ) >"${STUB_DIR}/resolve.out" 2>"${STUB_DIR}/trace.err"
  expect_contains "xtrace output" "+ split_image_ref ${ghcr_ref}" "${STUB_DIR}/trace.err"
  expect_contains "resolved output" "@${digest_1}" "${STUB_DIR}/resolve.out"
  expect_contains "credential sent on stdin" "$ghcr_auth_value" "${STUB_DIR}/curl.1.stdin"
  expect_contains "token sent on stdin" "$ghcr_token" "${STUB_DIR}/curl.2.stdin"
  expect_not_contains "auth value in xtrace" "$ghcr_auth_value" "${STUB_DIR}/trace.err"
  expect_not_contains "password in xtrace" "$ghcr_password" "${STUB_DIR}/trace.err"
  expect_not_contains "token in xtrace" "$ghcr_token" "${STUB_DIR}/trace.err"
  expect_not_contains "pull secret in xtrace" "$secret_b64" "${STUB_DIR}/trace.err"
  expect_not_contains "auth value in curl arguments" "$ghcr_auth_value" "${STUB_DIR}/curl.args"
  expect_not_contains "token in curl arguments" "$ghcr_token" "${STUB_DIR}/curl.args"

  # head_manifest_digest turns xtrace and allexport back on in the calling shell.
  reset_stubs
  opts="$(
    {
      set -x -a
      head_manifest_digest "$ghcr_ref" greymatter-io/builder safelogic 10 >/dev/null
      printf '%s' "$-"
    } 2>"${STUB_DIR}/head.err"
  )"
  expect_contains "head_manifest_digest ran" "+ head_manifest_digest ${ghcr_ref}" "${STUB_DIR}/head.err"
  expect_not_contains "auth value in head_manifest_digest xtrace" "$ghcr_auth_value" "${STUB_DIR}/head.err"
  expect_not_contains "token in head_manifest_digest xtrace" "$ghcr_token" "${STUB_DIR}/head.err"
  expect_eq "head_manifest_digest: xtrace on" "x" "$(tr -cd 'x' <<<"$opts")"
  expect_eq "head_manifest_digest: allexport on" "a" "$(tr -cd 'a' <<<"$opts")"

  # read_pull_secret_auth does the same. Its stdout is the credential, so the
  # test sends stdout to a file. An assignment under xtrace prints the value.
  reset_stubs
  opts="$(
    {
      set -x -a
      read_pull_secret_auth "$ghcr_ref" 10 >"${STUB_DIR}/auth.out"
      printf '%s' "$-"
    } 2>"${STUB_DIR}/auth.err"
  )"
  expect_contains "read_pull_secret_auth ran" "+ read_pull_secret_auth ${ghcr_ref}" "${STUB_DIR}/auth.err"
  expect_not_contains "auth value in read_pull_secret_auth xtrace" "$ghcr_auth_value" "${STUB_DIR}/auth.err"
  expect_eq "read_pull_secret_auth: xtrace on" "x" "$(tr -cd 'x' <<<"$opts")"
  expect_eq "read_pull_secret_auth: allexport on" "a" "$(tr -cd 'a' <<<"$opts")"
  expect_line "read_pull_secret_auth: output" "$ghcr_auth_value" "${STUB_DIR}/auth.out"
  ((fails == 0))
}

# apply_case <always pull> <image> [<pull secret>] runs
# apply_step_image_resolution under `set -euo pipefail` with the plugin
# variables set to the arguments. The value "<unset>" leaves a variable unset,
# and <pull secret> defaults to "<unset>". It prints the exported image, the
# exported always-pull value, and the exit code, separated by "|".
apply_case() {
  (
    set -euo pipefail
    unset BUILDKITE_PLUGIN_K8S_ALWAYS_PULL BUILDKITE_PLUGIN_K8S_IMAGE BUILDKITE_PLUGIN_K8S_IMAGE_PULL_SECRET
    if [[ "$1" != "<unset>" ]]; then
      export BUILDKITE_PLUGIN_K8S_ALWAYS_PULL="$1"
    fi
    if [[ "$2" != "<unset>" ]]; then
      export BUILDKITE_PLUGIN_K8S_IMAGE="$2"
    fi
    if [[ "${3-<unset>}" != "<unset>" ]]; then
      export BUILDKITE_PLUGIN_K8S_IMAGE_PULL_SECRET="$3"
    fi
    local rc=0
    apply_step_image_resolution 2>"${STUB_DIR}/apply.err" || rc=$?
    printf '%s|%s|%s\n' \
      "$(printenv BUILDKITE_PLUGIN_K8S_IMAGE || echo '<unset>')" \
      "$(printenv BUILDKITE_PLUGIN_K8S_ALWAYS_PULL || echo '<unset>')" \
      "$rc"
  )
}

test_apply_exports() {
  setup_stubs
  local got resolved="ghcr.io/greymatter-io/builder@${digest_3}"

  # Replace resolve_step_image with a stub that records each call.
  resolve_step_image() {
    printf '%s\n' "$1" >>"${STUB_DIR}/resolve.calls"
    if [[ "${STUB_RESOLVE_EXIT:-0}" != 0 ]]; then
      return "$STUB_RESOLVE_EXIT"
    fi
    printf '%s\n' "${STUB_RESOLVE_OUTPUT:-}"
  }
  export STUB_RESOLVE_OUTPUT="$resolved"

  got="$(apply_case true "$ghcr_ref")"
  expect_eq "always-pull true" "${resolved}|false|0" "$got"
  expect_line "always-pull true: resolve call" "$ghcr_ref" "${STUB_DIR}/resolve.calls"
  expect_eq "always-pull true: stderr lines" 0 "$(line_count "${STUB_DIR}/apply.err")"

  rm -f "${STUB_DIR}/resolve.calls"
  got="$(apply_case true "$ghcr_ref" "my-registry-secret")"
  expect_eq "other pull secret" "${resolved}|false|0" "$got"
  expect_line "other pull secret: resolve call" "$ghcr_ref" "${STUB_DIR}/resolve.calls"

  rm -f "${STUB_DIR}/resolve.calls"
  got="$(apply_case false "$ghcr_ref")"
  expect_eq "always-pull false" "${ghcr_ref}|false|0" "$got"
  expect_absent "always-pull false: resolve calls" "${STUB_DIR}/resolve.calls"

  got="$(apply_case "<unset>" "$ghcr_ref")"
  expect_eq "always-pull unset" "${ghcr_ref}|<unset>|0" "$got"
  expect_absent "always-pull unset: resolve calls" "${STUB_DIR}/resolve.calls"

  got="$(apply_case true "$nexus_ref")"
  expect_eq "Nexus image" "${nexus_ref}|true|0" "$got"
  expect_absent "Nexus image: resolve calls" "${STUB_DIR}/resolve.calls"
  expect_eq "Nexus image: stderr lines" 0 "$(line_count "${STUB_DIR}/apply.err")"

  got="$(apply_case true "quay.io/greymatter/builder:safelogic")"
  expect_eq "quay.io image" "quay.io/greymatter/builder:safelogic|true|0" "$got"
  expect_absent "quay.io image: resolve calls" "${STUB_DIR}/resolve.calls"
  expect_eq "quay.io image: stderr lines" 0 "$(line_count "${STUB_DIR}/apply.err")"

  got="$(apply_case true "ghcr.io:443/greymatter-io/builder:safelogic")"
  expect_eq "ghcr.io with a port" "ghcr.io:443/greymatter-io/builder:safelogic|true|0" "$got"
  expect_absent "ghcr.io with a port: resolve calls" "${STUB_DIR}/resolve.calls"

  got="$(apply_case true "${ghcr_ref}@${digest_1}")"
  expect_eq "digest reference" "${ghcr_ref}@${digest_1}|true|0" "$got"
  expect_absent "digest reference: resolve calls" "${STUB_DIR}/resolve.calls"
  expect_eq "digest reference: stderr lines" 0 "$(line_count "${STUB_DIR}/apply.err")"

  got="$(apply_case true "<unset>")"
  expect_eq "image unset" "<unset>|true|0" "$got"
  expect_absent "image unset: resolve calls" "${STUB_DIR}/resolve.calls"

  got="$(apply_case true "$ghcr_ref" "")"
  expect_eq "empty pull secret" "${ghcr_ref}|true|0" "$got"
  expect_absent "empty pull secret: resolve calls" "${STUB_DIR}/resolve.calls"
  expect_eq "empty pull secret: stderr lines" 0 "$(line_count "${STUB_DIR}/apply.err")"

  export STUB_RESOLVE_EXIT=1
  got="$(apply_case true "$ghcr_ref")"
  expect_eq "resolution failure" "${ghcr_ref}|true|0" "$got"
  expect_eq "resolution failure: stderr lines" 1 "$(line_count "${STUB_DIR}/apply.err")"
  expect_line "resolution failure: log line" \
    "Warning: using the tag because step image resolution failed for ${ghcr_ref}" "${STUB_DIR}/apply.err"
  ((fails == 0))
}

overall=0

# report <name> <exit code> prints PASS or FAIL for a test.
report() {
  if [[ "$2" == 0 ]]; then
    echo "PASS $1"
  else
    echo "FAIL $1"
    overall=1
  fi
}

(test_ghcr_host)
report test_ghcr_host $?
(test_split)
report test_split $?
(test_metadata_key)
report test_metadata_key $?
(test_parse_manifest_head)
report test_parse_manifest_head $?
(test_resolves_and_stores)
report test_resolves_and_stores $?
(test_uses_metadata)
report test_uses_metadata $?
(test_fallback_on_error)
report test_fallback_on_error $?
(test_other_hosts_unchanged)
report test_other_hosts_unchanged $?
(test_no_credentials_leak)
report test_no_credentials_leak $?
(test_apply_exports)
report test_apply_exports $?

exit "$overall"
