# Kubernetes Buildkite Plugin

[![Build Status](https://badge.buildkite.com/c061bcad854e7a95c03d1baebfab8a01dc25768dab272dd8e5.svg)](https://buildkite.com/embark-studios/k8s-buildkite-plugin)
[![Contributor Covenant](https://img.shields.io/badge/contributor%20covenant-v1.4%20adopted-ff69b4.svg)](CODE_OF_CONDUCT.md)
[![Embark](https://img.shields.io/badge/embark-open%20source-blueviolet.svg)](https://github.com/EmbarkStudios)

An opinionated [Buildkite plugin](https://buildkite.com/docs/agent/v3/plugins) for running pipeline steps as [Kubernetes Jobs](https://kubernetes.io/docs/concepts/workloads/controllers/jobs-run-to-completion/) on a cluster with minimal effort.

The plugin tries to stay reasonably compatible with the [Docker plugin](https://github.com/buildkite-plugins/docker-buildkite-plugin) to make it easy to change pipelines to run on a cluster. It also takes lots of inspiration from the [kustomize-job-buildkite-plugin](https://github.com/MYOB-Technology/kustomize-job-buildkite-plugin).

## Quirks & Issues

Since the step isn't actually performed by the build-agent itself, but in a separately scheduled (and isolated) container, a few things don't work as on a "normal" build-agent.

The build step container will have the `buildkite-agent` binary mounted at `/usr/local/bin/buildkite-agent` to allow using the agent subcommands for annotations, metadata and artifacts directly.

This behavior may be disabled by setting `mount-buildkite-agent: false` in the pipeline.

> ** Note: ** The user is responsible for making sure the container specified in `image` contains any external dependencies required by the otherwise statically linked buildkite-agent binary. This includes certificate authorities, and possibly git and ssh depending on how it's being used.

### Build artifacts

As the build-agent doesn't run in the same container as the actual commands, automatic upload of artifacts specified in `artifact_paths` won't work.
A workaround to this is to run `buildkite-agent artifact upload ...` as a command in the step itself.

### Repository checkout

The repository is cloned once per step, by the `bootstrap` init container in the job pod. That
container runs `buildkite-agent bootstrap --phases=checkout`, fetches through the git mirror at
`/git-mirrors`, and checks out `BUILDKITE_COMMIT` into the build volume that the step container
mounts. The step runs on that checkout.

The agent that runs the plugin does not clone the repository. The plugin's `environment` hook
exports `BUILDKITE_SKIP_CHECKOUT=true`, and the agent runs plugin `environment` hooks before its
checkout phase, so the agent skips its checkout. The agent still creates the checkout directory
and runs the plugin's `command` hook from it; the hooks read no files from that directory. Two
cases keep the agent's checkout:

- On macOS agents the `command` hook runs the step on the agent itself, so the `environment` hook
  leaves `BUILDKITE_SKIP_CHECKOUT` unset there.
- An agent started with `--checkout-override-mode=strict` or `--no-command-eval` ignores
  `BUILDKITE_SKIP_CHECKOUT` from plugin hooks and checks out as usual.

The job pod receives every `BUILDKITE_*` variable from the agent's environment, including
`BUILDKITE_SKIP_CHECKOUT=true` and `BUILDKITE_PLUGINS`. `lib/job.jsonnet` drops any incoming
`BUILDKITE_SKIP_CHECKOUT`, including one set through the `environment` option, and sets exactly one
`BUILDKITE_SKIP_CHECKOUT=false` on both pod containers. It also drops
`BUILDKITE_GIT_COMMIT_VERIFICATION` when the value is empty: agent v3 exports the empty string when
the setting is unset, and the agent v4 bootstrap rejects it. `--phases=checkout` skips the plugin and
command phases, so the init container loads no plugins (this plugin included) and runs no command,
no `pre-exit` hook and no artifact upload. The global and repository-local `post-checkout` hooks
still run in the init container.

The agent leaves its checkout directory as it was: empty on an agent that has never checked out
the pipeline, or holding whatever commit an earlier job on that agent checked out, such as the
pipeline upload step. Anything on the agent that reads repository files reads that directory, not
`BUILDKITE_COMMIT`. That covers `artifact_paths` (already unusable, see above), repository-local
hooks under `.buildkite/hooks` that the agent runs, and any other plugin listed on the same step.


## Example

```yaml
steps:
  - command: "echo 'Hello, World!'"
    plugins:
      - EmbarkStudios/k8s:
          image: alpine
```

If you want to control how your command is passed to the container, you can use the `command` parameter on the plugin directly:

```yaml
steps:
  - plugins:
      - EmbarkStudios/k8s:
          image: "embarkstudios/fortune"
          always-pull: true
          command: ["startrek"]
```

You can pass in additional environment variables, including values from a [Secret](https://kubernetes.io/docs/concepts/configuration/secret/):

```yaml
steps:
  - command:
      - "yarn install"
      - "yarn run test"
    plugins:
      - EmbarkStudios/k8s:
          image: "node:7"
          environment:
            - "MY_SPECIAL_BUT_PUBLIC_VALUE=kittens"
          environment-from-secret:
            - "kitten-secrets"
```

Using External Secrets
```yaml
steps:
  - command:
      - az login -u $(< /externalsecrets/azuser) -p $(< /externalsecrets/azpassword)
    plugins:
      - EmbarkStudios/k8s:
          image: mcr.microsoft.com/azure-cli
          secret-store: vault-external-store
          external-secrets:
          - "azuser:secret/azure:azure-user"
          - "azpassword:secret/azure:azure-password"
```

## Configuration

### Required

### `image` (required, string)

The name of the container image to use.

Example: `golang:1.12.5`

### Optional

### `always-pull` (optional, boolean)

Whether to always pull the latest image before running the command. Sets [imagePullPolicy](https://kubernetes.io/docs/concepts/containers/images/#updating-images) on the step container only. If `false`, the value `IfNotPresent` is used. The `bootstrap` init container always uses `IfNotPresent`, whatever this is set to; the `init-image` section describes how its image is refreshed.

Default: `false`

#### Step images on GHCR

When `always-pull` is `true` and the `image` is on `ghcr.io`, the plugin runs the image by digest with `imagePullPolicy: IfNotPresent`. The host must be exactly `ghcr.io`, with no port. A node that already has that digest starts the step without a pull. The plugin does not change an `image` that has a digest. It also does not change the `image` when `image-pull-secret` is an empty string.

The plugin does not resolve an image on any other registry. This includes Nexus (`download.greymatter.io` and its subdomains). The step container runs that image by its tag, and the plugin logs no warning. The step container gets `imagePullPolicy: Always` when `always-pull` is `true`, and `IfNotPresent` when it is `false`.

The plugin reads the GHCR credential from the `nexus-agent-pull-secret` secret. It reads this secret even when `image-pull-secret` names a different secret. The secret has the type `kubernetes.io/dockerconfigjson`. The plugin uses the `auth` value of the `ghcr.io` entry in `auths`, which is the base64 encoding of `<user>:<token>`. Use a token that can read the package. The plugin does not read the `username` and `password` fields of the entry. An image on `ghcr.io` needs the `ghcr.io` entry, even when the image is public. The `.dockerconfigjson` value has this shape:

```json
{
  "auths": {
    "ghcr.io": {
      "auth": "BASE64_OF_USER_COLON_TOKEN"
    }
  }
}
```

- In the first job of a build that uses the `image`, the plugin gets a token from the GHCR token endpoint. It sends one `GET` request to `https://ghcr.io/token?service=ghcr.io&scope=repository:<repository>:pull`. That request sends the credential with Basic authentication. The plugin reads the token from the `token` field of the JSON response.
- Then the plugin gets the digest with one manifest `HEAD` request. That request sends the token with Bearer authentication, because GHCR does not accept Basic authentication on a manifest request. The plugin stores the digest in build meta-data and logs `Step image <image> resolved to <digest>`.
- In later jobs of the build that use the same `image`, the plugin reads the digest from build meta-data. It sends no request to GHCR. It logs `Step image <image> from build meta-data: <digest>`. A retried job also reads the digest of its build. All jobs in a build that use the same `image` run the same digest. A push to the tag during the build does not change that digest.
- The step container gets the image `ghcr.io/<repository>@<digest>` and `imagePullPolicy: IfNotPresent`. The plugin prints that reference in the `+++ Running image:` header. In the job pod environment, `BUILDKITE_PLUGIN_K8S_IMAGE` is that reference and `BUILDKITE_PLUGIN_K8S_ALWAYS_PULL` is `false`.

If the plugin cannot get a digest, it logs one `Warning: step image <image>: <cause>` line. Then it logs `Warning: using the tag because step image resolution failed for <image>`. The step container runs the image by tag with `imagePullPolicy: Always`. The causes include:

- A missing `nexus-agent-pull-secret` secret, or a secret with no `ghcr.io` entry.
- A token endpoint response other than `200`, or a token response with no valid `token` field.
- A manifest response other than `200`, or a manifest response with no valid `Docker-Content-Digest` header.
- A build meta-data error.
- A request that takes longer than the `BUILDKITE_PLUGIN_K8S_IMAGE_RESOLVE_TIMEOUT_SEC` time limit.

### ``image-pull-secret`` (optional, string)

The name of the secret that holds the credentials for a remote container registry. Default: `nexus-agent-pull-secret`, which the default `init-image` needs. Whatever you set, the job pod also carries `nexus-agent-pull-secret`; set it to an empty string to attach no secret at all.


### `command` (optional, array)

Sets the command for the container. Useful if the container image has an entrypoint, but requires extra arguments.

Note that [this has different meaning than in Docker](https://kubernetes.io/docs/tasks/inject-data-application/define-command-argument-container/#notes). This sets the `args` field for the Container.

This option can't be used if your step already has a top-level, non-plugin `command` option present.

Examples: `[ "/bin/mycommand", "-c", "test" ]`, `["arg1", "arg2"]`

### `entrypoint` (optional, string)

Override the image’s default entrypoint.

Note that [this has different meaning than in Docker](https://kubernetes.io/docs/tasks/inject-data-application/define-command-argument-container/#notes). This sets the `command` field for the Container.

Example: `/my/custom/entrypoint.sh`

### `environment` (optional, array)

An array of additional environment variables to pass into to the docker container. Items can be specified as `KEY=value`.

Example: `[ "FOO=bar", "MY_SPECIAL_BUT_PUBLIC_VALUE=kittens" ]`

### `environment-from-secret` (optional, string or array)

One or more [Secrets](https://kubernetes.io/docs/concepts/configuration/secret/) that should be added to the container as environment variables. Each key in the secret will be exposed as an environment variable. If specified as an array, all listed secrets will be added in order.

Example: `my-secrets`

### `init-environment-from-secret` (optional, string or array)

One or more [Secrets](https://kubernetes.io/docs/concepts/configuration/secret/) that should be added to the [job init container](https://kubernetes.io/docs/concepts/workloads/pods/init-containers/) as environment variables. Each key in the secret will be exposed as an environment variable. If specified as an array, all listed secrets will be added in order.

Example: `my-secrets`

### `init-image` (optional, string)

Override the [job initContainer](https://kubernetes.io/docs/concepts/workloads/pods/init-containers/). A buildkite-agent binary is expected to exist to do the checkout, along with git and ssh. The default is `ghcr.io/greymatter-io/buildkite-agent:4.19.0`, a multi-arch image (the upstream default `embarkstudios/k8s-buildkite-agent` is amd64-only and fails on the ARM builder pool). The tag is the agent version that the build-system agent Deployments run. Move it only after every agent runs the new version. Each agent clones this plugin once per container, so restart the agent Deployments to roll a change of the default. The image is a private GHCR package, so the step needs an `image-pull-secret` with a `ghcr.io` login. If set to an empty string no init container is used.

The init container always uses `imagePullPolicy: IfNotPresent`, so a job pod takes the init image from the node's image cache and pulls it only when the node does not hold it; `always-pull` does not apply to it. In the Greymatter build cluster the `buildkite-image-prepull` DaemonSet (build-system `infra/k8s/buildkite/image-prepull.yaml`) pulls the agent image onto every builder node. After a new agent image is published, run `kubectl rollout restart daemonset/buildkite-image-prepull -n buildkite` to re-pull it on every node.

Example: `embarkstudios/k8s:1.0.0`

### `privileged` (optional, boolean)

Wether to run the container in [privileged mode](https://kubernetes.io/docs/concepts/workloads/pods/pod/#privileged-mode-for-pod-containers).

### `secret-name` (optional, string)

The name of the secret containing the buildkite agent token and, optionally, ssh or git credentials used for bootstrapping in the init container.

### `agent-token-secret-key` (optional, string)

The key of the secret value containing the buildkite agent token, within the secret specified in `secret-name`.

### `git-credentials-secret-name` (optional, string)

The name of the secret containing the git credentials used for checking out source code with HTTPS.

### `git-credentials-secret-key` (optional, string)

The key of the secret value containing the git credentials used for checking out source code with HTTPS.

The contents of this file will be used as the [git credential store](https://git-scm.com/docs/git-credential-store) file.

### `git-ssh-secret-name` (optional, string)

The name of the secret containing the git credentials used for checking out source code with SSH.

### `git-ssh-secret-key` (optional, string)

The key of the secret value containing the SSH key used when checking out source code with SSH as transport.

### `mount-hostpath` (optional, string or array)

Mount a host path as a directory inside the container. Must be in the form of `/host/path:/some/mount/path`.
Multiple host paths may be mounted by specifying a list of host/mount pairs.

Example: `my-secret:/my/secret`

### `mount-emptydir` (optional, string or array)

Mount an [emptyDir](https://kubernetes.io/docs/concepts/storage/volumes/#emptydir) volume at a
path inside the step container. Each entry is `<path>[:<sizeLimit>[:<name>]]`. Each path gets its
own `emptyDir` volume. The volume is on the disk of the node, and Kubernetes deletes it when the
job pod is deleted.

- `<path>` is the mount path in the step container.
- `<sizeLimit>` is optional. It sets the `sizeLimit` of the volume, for example `12Gi`. The kubelet
  evicts the pod when the volume holds more than its `sizeLimit`.
- `<name>` is optional. It sets the volume name. The default name is `emptydir-<index>`.

Use it for data that must not be on the overlay root filesystem of the container. For example,
container storage for a nested container runtime must be on a volume.

To set other options of the volume, such as `medium`, use [`patch`](#patch-optional-string).

Each path must be unique across all mounts of the step container. The API server rejects a pod
with two mounts at the same path.

When an entry has no `<name>`, the plugin names its volume `emptydir-<index>`. `<index>` is the
zero-based position of the entry among the non-empty entries. A `patch` that names one of these volumes therefore
depends on the order of the list. The plugin applies `patch` after it adds these volumes.

Example:
```yaml
mount-emptydir:
  - /var/lib/containers
  - /scratch:12Gi
  - /var/lib/containers/storage:128Gi:buildah-store-128gi
```

### `mount-secret` (optional, string or array)

Mount a secret as a directory inside the container. Must be in the form of `secretName:/some/mount/path`.
Multiple secrets may be mounted by specifying a list of secret/mount pairs.

Example: `my-secret:/my/secret`

### `mount-secret-permissions` (optional, string)

The file permissions for mounted secrets. Must be a decimal number representing the octal file mode.

Default: `256` (octal `0400` - read-only for owner)
Common values: `420` (octal `0644` - readable by all), `292` (octal `0444` - read-only for all)

Example: `420`

### `default-secret-name` (optional, string)

The name of the secret containing the buildkite agent token, ssh and git credentials used for bootstrapping in the init container. The key names of the secret are not configurable and as such must contain the following:
```yaml
  buildkite-agent-token: <token>
  git-credentials: <credentials>
  ssh-key: <sshkey>
```
This is useful if you have control over secret creation and would like to avoid explicitly providing the key and secret names.

Example: `buildkite-secret`

### `external-secrets` (optional, string or array)

**The [External Secrets Operator](https://external-secrets.io/) must be installed in your cluster to use the ``external-secrets`` arguments**.

Mount one or many secrets as a directory inside the container from an external source using [ExternalSecrets](https://external-secrets.io/). Must be in the form `secretKey:externalProperty:externalKey`.

`external-secrets-mount-path` can be set to change where the secrets are mounted, but they must all be mounted to the same location.
`secret-store` or `cluster-store` must be defined to specify what existing SecretStore to pull data from. Only one can be defined.

The plugin creates one ExternalSecret for each job, named after the job. After it creates the Job,
it sets the Job as the owner of the ExternalSecret. When Kubernetes deletes the Job, for example
after `ttlSecondsAfterFinished`, the garbage collector deletes the ExternalSecret and its Secret.
The `pre-exit` hook also deletes the ExternalSecret. The agent's service account needs `get` on
Jobs and `patch` on ExternalSecrets.

Example
```yaml
secret-store: vault-backend
external-secrets:
- "ciPassword:secret/dev/ci:ci-password"
- "ciUser:secret/dev/ci:ci-user"
```

Will create an ExternalSecret resource pulling from the vault-backend Secret Store, which will create a secret with keys `ciPassword` and `ciUser` using the values from the `secret/dev/ci` properties and `ci-password` and `ci-user` keys.

**This has only been tested with Vault, other keystores may or may not function as expected**

### `secret-store` (optional, string)

Describes the SecretStore to pull ExternalSecrets from.

Must be used with the ``external-secrets`` argument and cannot be used with the `cluster-store` argument

### `cluster-store` (optional, string)

Describes the ClusterStore to pull ExternalSecrets from.

Must be used with the ``external-secrets`` argument and cannot be used with the ``secret-store`` argument

### `mount-path-external-secrets` (optional,string)

Sets the mount path of the external secrets

Default: ``/externalsecrets``

### `build-path-host-path` (optional, string)

Optionally mount a [host path](https://kubernetes.io/docs/concepts/storage/volumes/#hostpath) to be used as base directory for buildkite builds. This allows local caching and incremental builds using fast local storage.

Should be used with some care, since the actual storage used is outside the control of Kubernetes itself.

Example: `/var/lib/buildkite/builds`

### `build-path-pvc` (optional, string)

Optionally mount an existing [Persistent Volume Claim](https://kubernetes.io/docs/concepts/storage/persistent-volumes/) used as backing storage for the build.

### `git-mirrors-host-path` (optional, string)

Optionally mount a [host path](https://kubernetes.io/docs/concepts/storage/volumes/#hostpath) to be used as [git-mirrors](https://forum.buildkite.community/t/shared-git-repository-checkouts-in-the-agent/443) path. This enables multiple pipelines to share a single git repository.

Should be used with some care, since the actual storage used is outside the control of Kubernetes itself.

Example: `/var/lib/buildkite/builds`

### `run-as-user` (optional, integer)
Set the uid of the user in the job container. Sets the `runAsUser` SecurityContext.

### `run-as-group` (optional, integer)
Set the gid of the user in the job container. Sets the `runAsGroup` Security Context.

### `resources-request-cpu` (optional, string, default `1750m`)

Sets [cpu request](https://kubernetes.io/docs/concepts/configuration/manage-compute-resources-container/) for the build container. Pass an empty string to request no CPU at all.

### `resources-limit-cpu` (optional, string)

Sets [cpu limit](https://kubernetes.io/docs/concepts/configuration/manage-compute-resources-container/) for the build container. No default; with no limit a step bursts into whatever the node has spare.

### `resources-request-memory` (optional, string, default `1536Mi`)

Sets [memory request](https://kubernetes.io/docs/concepts/configuration/manage-compute-resources-container/) for the build container. Pass an empty string to request no memory at all.

### `resources-limit-memory` (optional, string)

Sets [memory limit](https://kubernetes.io/docs/concepts/configuration/manage-compute-resources-container/) for the build container. No default.

#### Why the requests are defaulted

This is a greymatter fork change; upstream leaves both requests empty.

A container with no CPU or memory request scores identically on every node under
the scheduler's `NodeResourcesFit` plugin, so placement falls through to the next
tie-break, `ImageLocality`, which prefers nodes that already have the image
cached. Jobs then pile onto warm nodes while a freshly scaled-up builder sits
almost empty. Any non-zero request restores meaningful resource scoring.

The defaults are sized against the 8-core builders (`Standard_D8ads_v5` x86 and
`Standard_D8pls_v5` ARM, both 7820m CPU allocatable), less roughly 380m of
DaemonSets, leaving about 7440m for jobs. At `1750m` four jobs fit on a node and a
fifth does not, so a Go build, test or lint step that uses every core it can get
has two cores to itself when the node is full. Memory stays at `1536Mi`; four of
those is 6Gi of the 29Gi allocatable, so memory does not decide placement. The
same values apply on both pools, so one pair of defaults covers both.

The numbers come from a sample of 20 concurrent step containers: CPU median
1527m and mean 2136m, memory median 1135Mi, mean 1127Mi and max 2310Mi. The
memory request sits just above the observed median rather than the max, and the
CPU request below the mean, on purpose. These are scheduling floors, not caps,
and no limits are set, so a heavy step still bursts. Sizing to the observed
maximum would halve builder density to buy headroom that CPU shares already
provide. A step that genuinely needs a guaranteed floor should set
`resources-request-cpu` / `resources-request-memory` explicitly.

The `bootstrap` init container gets a smaller fixed request (`100m` CPU, `256Mi`
memory). It is deliberately not configurable: a pod's effective scheduling
request is `max(max(init requests), sum(container requests))`, so while the init
request stays below the step request it has no effect on how many jobs fit per
node and there is nothing useful to tune.

### `service-account-name` (optional, string)

Sets the [service account](https://kubernetes.io/docs/tasks/configure-pod-container/configure-service-account/) for the build container.

Default: `default`

### `automount-service-account-token` (optional, boolean)

Sets `automountServiceAccountToken` in the pod spec of the job. With `false`, the job pod gets no
service account token. Use `false` when the step does not call the Kubernetes API of the cluster
that runs the job.

The plugin accepts `true` and `false` in any letter case. Any other value stops the step with an
error.

When the option is not set, the pod spec has no `automountServiceAccountToken` field, and the
setting of the service account applies.

Example: `false`

### `use-agent-node-affinity` (optional, boolean)

Accepted and ignored. The job's node placement comes from the agent's queue tag (see
[Node placement](#node-placement)), not from the agent pod's own scheduling fields. Setting
this option prints a notice in the step log and changes nothing.

### Node placement

Every node pool in the build cluster carries the label and the `NoSchedule` taint
`greymatter.io/build-system=<pool>`. The job pod gets the `nodeSelector` and toleration for
its pool from the queue the agent serves, which the agent exports to hooks as
`BUILDKITE_AGENT_META_DATA_QUEUE`:

| Agent queue | Pool | `kubernetes.io/arch` |
|---|---|---|
| `k8s-amd64` | `builders` | `amd64` |
| `k8s-arm64` | `builders` | `arm64` |
| anything else, including `k8s-agent` | `builders` | `amd64` |

So a step's `agents: { queue: k8s-arm64 }` is what makes its job run on an arm64 builder; where
the agent pod itself runs does not matter. No job runs on the `agent_pool` nodes: they are sized
for the agent pods and the pipeline-upload steps those run in place, so a step on the `k8s-agent`
queue that uses this plugin still gets an amd64 builder. Use [`patch`](#patch-optional-string) to change the
placement of an individual step.

### Pod startup phases

After the step ends, the plugin prints a `Pod startup` section in the job log. It shows the node
that ran the pod and how long each startup phase took:

| Phase | From | To |
|---|---|---|
| `wait for node` | Pod created | `PodScheduled` condition |
| `sandbox` | `PodScheduled` | `PodReadyToStartContainers` condition (pod sandbox and network) |
| `init containers` | `PodReadyToStartContainers` | `Initialized` condition (bootstrap checkout) |
| `step start` | `Initialized` | Start of the `step` container (image pull and start) |

The kubelet sets `PodReadyToStartContainers`. The condition is GA in Kubernetes 1.37. The kubelet
sets it to `False` when the pod ends, so the plugin also reads the pod after the bootstrap init
container ends and takes the condition time from that read. A phase
with a missing start or end time shows `n/a`. The times have a resolution of one second. The
section does not change the exit status of the step.

### `workdir` (optional, string)

Override the working directory to run the command in, inside the container. The default is the build directory where the buildkite bootstrap and git checkout runs.

### `patch` (optional, string)

(Advanced / hack use). Provide a [jsonnet](https://jsonnet.org/) function to transform the resulting job manifest.

Example:
```
patch: |
  function(job) job {
    spec+: {
      template+: {
        spec+: {
          tolerations: [ { key: 'foo', value: 'bar', operator: 'Equal', effect: 'NoSchedule' }, ],
        },
      },
    },
  }
```

### `print-resulting-job-spec` (optional, boolean)

If set to `true`, the resulting k8s job spec is printed to the log. This can be useful when debugging.

### `print-resulting-secret-spec` (optional, boolean)

If external secrets are being used, will print the secret spec to the log. This can be useful when debugging.

### `job-backoff-limit` (optional, integer)

Configures [`spec.backoffLimit`](https://kubernetes.io/docs/concepts/workloads/controllers/job/#pod-backoff-failure-policy) to enable retries of job's pod creation.
Default value: `0`.

### `job-ttl-seconds-after-finished` (optional, integer)

Configures [`spec.ttlSecondsAfterFinished`](https://kubernetes.io/docs/concepts/workloads/controllers/ttlafterfinished/) on the k8s job, requires TTL Controller enabled in the cluster, otherwise ignored.
Default value: `86400`.

### `jobs-cleanup-via-plugin` (optional, boolean)

If set to `true`, the plugin cleans up k8s jobs older than 1 day even if they're still running.
Default value: `true`.

If you have [TTL Controller](https://kubernetes.io/docs/concepts/workloads/controllers/ttlafterfinished/) enabled or some other means to cleanup finished jobs, it is recommended to set the value to `false` in order to reduce load on k8s api servers.

### `job-cleanup-after-finished-via-plugin` (optional, boolean)

If set to `true` plugin cleans up finished k8s job.
Default value: `true`.

If you have TTL controller or https://github.com/lwolf/kube-cleanup-operator running, it is highly recommended to set the value to `false` to reduce load on k8s api servers.

### `record-step-usage` (optional, boolean)

Records the CPU time and the peak memory of the step container in build meta-data.
Default value: `true`.

The option applies to a step that has a top-level `command`. The plugin then runs the
command in a POSIX `sh` wrapper, so the step image must have `/bin/sh`. Steps that use
the plugin `entrypoint` or `command` options do not get the wrapper.

The wrapper runs the command in a child `/bin/sh -c` and waits for it. It forwards
SIGTERM and SIGINT to the child as SIGTERM. When the child ends, the wrapper reads
the cgroup v2 files `cpu.stat` (`usage_usec`) and `memory.peak` of the step container.
It prints one line at the end of the step log, and exits with the exit status of
the command:

```
gm-ci-usage v=1 cpu_usec=123456789 mem_peak_bytes=1610612736
```

A value that the wrapper cannot read is not in the line. After the step container ends,
the command hook stores the part after `gm-ci-usage ` in the build meta-data key
`gm-ci-usage:<BUILDKITE_JOB_ID>`. When the hook cannot read the line or set the
meta-data, it prints a note. The exit status of the job does not change.

Set the option to `false` to run the command with `/bin/sh -c` and no wrapper.

## Low Level Configuration via Environment Variables

Some of the plugin options can be configured via environment variables as following ([also see Buildkite docs](https://buildkite.com/docs/pipelines/environment-variables#defining-your-own)):

```yaml
env:
  BUILDKITE_PLUGIN_K8S_JOB_APPLY_RETRY_INTERVAL_SEC: "10"
```

### BUILDKITE_PLUGIN_K8S_JOB_APPLY_RETRY_INTERVAL_SEC

- Configures the interval between attempts to schedule the k8s job
- Default: `5`
- Unit type: integer seconds

### BUILDKITE_PLUGIN_K8S_JOB_APPLY_TIMEOUT_SEC

- Configures the total time limit across attempts to schedule the k8s job
- Default: `120`
- Unit type: integer seconds

### BUILDKITE_PLUGIN_K8S_JOB_STATUS_RETRY_INTERVAL_SEC

- Configures the pause before retrying a k8s job status watch that failed, and the interval between attempts to read the job pod's exit code
- Default: `5`
- Unit type: integer seconds

### BUILDKITE_PLUGIN_K8S_POD_DISCOVERY_RETRY_INTERVAL_SEC

- Configures the interval between attempts to find the k8s job's pod
- Default: `1`
- Unit type: integer seconds

### BUILDKITE_PLUGIN_K8S_LOG_COMPLETE_RETRY_INTERVAL_SEC

- Configures the interval between attempts to verify that log streaming has ended
- Default: `1`
- Unit type: integer seconds

### BUILDKITE_PLUGIN_K8S_LOG_COMPLETE_TIMEOUT_SEC

- Configures the total time limit across attempts to verify that log streaming has ended
- Default: `30`
- Unit type: integer seconds

### BUILDKITE_PLUGIN_K8S_LOG_RETRY_INTERVAL_SEC

- Configures the interval between attempts to stream job logs
- Default: `3`
- Unit type: integer seconds

### BUILDKITE_PLUGIN_K8S_LOG_ATTEMPT_TIMEOUT_SEC

- Configures time limit for a _single_ plugin attempt to stream job logs
- Default: `5`
- Unit type: integer seconds

### BUILDKITE_PLUGIN_K8S_JOB_CLEANUP_RETRY_INTERVAL_SEC

- Configures the interval between attempts to cleanup finished jobs
- Default: `5`
- Unit type: integer seconds

### BUILDKITE_PLUGIN_K8S_JOB_CLEANUP_TIMEOUT_SEC

- Configures the total time limit across attempts to cleanup finished jobs
- Default: `60`
- Unit type: integer seconds

### BUILDKITE_PLUGIN_K8S_IMAGE_RESOLVE_TIMEOUT_SEC

- Configures the time limit for each of the three calls that resolve a GHCR step image: `kubectl get secret`, the token request, and the manifest `HEAD` request
- Default: `10`
- Unit type: integer seconds

## Contributing

We welcome community contributions to this project.

Please read our [Contributor Guide](CONTRIBUTING.md) for more information on how to get started.

## License

Licensed under either of

* Apache License, Version 2.0, ([LICENSE-APACHE](LICENSE-APACHE) or http://www.apache.org/licenses/LICENSE-2.0)
* MIT license ([LICENSE-MIT](LICENSE-MIT) or http://opensource.org/licenses/MIT)

at your option.

### Contribution

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in the work by you, as defined in the Apache-2.0 license, shall be dual licensed as above, without any additional terms or conditions.
