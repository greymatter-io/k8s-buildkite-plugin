local identity = function(f) f;

local numberSuffix(s) =
  local t = std.split(s, '_');
  std.format('%05s', t[std.length(t) - 1]);

local labelChars = std.set(std.stringChars('abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'));
local labelValue(s) =
  local sanitizedValue = std.join('', [
    if std.setMember(c, labelChars) then c else ''
    for c in std.stringChars(s)
  ]);
  if std.length(sanitizedValue) < 63 then sanitizedValue else std.substr(sanitizedValue, 0, 63);

function(jobName, agentEnv={}, stepEnvFile='', patchFunc=identity) patchFunc({
  local buildSubPath = std.join('/', [
    env.BUILDKITE_AGENT_NAME,
    env.BUILDKITE_ORGANIZATION_SLUG,
    env.BUILDKITE_PIPELINE_SLUG,
  ]),

  local env = {
    BUILDKITE_TIMEOUT: '10',
    BUILDKITE_PLUGIN_K8S_SECRET_NAME: 'buildkite',
    BUILDKITE_PLUGIN_K8S_DEFAULT_SECRET_NAME: '',
    BUILDKITE_PLUGIN_K8S_GIT_CREDENTIALS_SECRET_KEY: '',
    BUILDKITE_PLUGIN_K8S_GIT_CREDENTIALS_SECRET_NAME: '',
    BUILDKITE_PLUGIN_K8S_GIT_SSH_SECRET_KEY: '',
    BUILDKITE_PLUGIN_K8S_GIT_SSH_SECRET_NAME: '',
    BUILDKITE_PLUGIN_K8S_AGENT_TOKEN_SECRET_KEY: 'buildkite-agent-token',
    // The agent's `queue` tag, exported by the agent as BUILDKITE_AGENT_META_DATA_QUEUE.
    // Empty when the agent has no queue tag. See queuePlacement below.
    BUILDKITE_AGENT_META_DATA_QUEUE: '',
    // Multi-arch. The upstream default (embarkstudios/k8s-buildkite-agent, amd64 only) fails with
    // "exec format error" whenever a job lands on the ARM builder pool.
    // The tag is the agent version that the build-system agent Deployments run
    // (infra/k8s/buildkite/agent-deployment.yaml). Move it only after every agent runs the new
    // version, and roll it with an agent restart: each agent clones this plugin once per container.
    BUILDKITE_PLUGIN_K8S_INIT_IMAGE: 'ghcr.io/greymatter-io/buildkite-agent:4.19.0',
    BUILDKITE_PLUGIN_K8S_ALWAYS_PULL: false,
    // Needed to pull the default init image above from the private registry. See
    // imagePullSecrets below: the Nexus secret is always attached as well.
    BUILDKITE_PLUGIN_K8S_IMAGE_PULL_SECRET: 'nexus-agent-pull-secret',
    BUILDKITE_PLUGIN_K8S_MOUNT_PATH_EXTERNAL_SECRETS: "/externalsecrets",
    BUILDKITE_PLUGIN_K8S_BUILD_PATH_HOST_PATH: '',
    BUILDKITE_PLUGIN_K8S_BUILD_PATH_PVC: '',
    BUILDKITE_PLUGIN_K8S_GIT_MIRRORS_HOST_PATH: '',
    BUILDKITE_PLUGIN_K8S_RUN_AS_USER: '',
    BUILDKITE_PLUGIN_K8S_RUN_AS_GROUP: '',
    BUILDKITE_PLUGIN_K8S_MOUNT_SECRET: '',
    BUILDKITE_PLUGIN_K8S_MOUNT_SECRET_PERMISSIONS: '256', // octal `0400` - read-only for owner
    BUILDKITE_PLUGIN_K8S_MOUNT_BUILDKITE_AGENT: 'true',
    BUILDKITE_PLUGIN_K8S_PRIVILEGED: 'false',
    // Defaults are requests, not limits. Upstream leaves both empty, which is the
    // bug these values fix: a pod with no request scores identically on every node
    // under NodeResourcesFit, so the scheduler's tie-break falls through to
    // ImageLocality and jobs pile onto whichever nodes already have the images
    // cached. A freshly scaled-up builder stays nearly empty while warm nodes
    // thrash. Any non-zero request restores meaningful resource scoring.
    //
    // Sized against the 8-core builders (aks-builders-* Standard_D8ads_v5 and
    // aks-buildersarm-* Standard_D8pls_v5, both 7820m CPU allocatable) minus
    // roughly 380m of DaemonSets, so about 7440m is really available to jobs.
    // 4 * 1750m = 7000m fits and 5 * 1750m does not, so four concurrent jobs
    // land per builder and each has two cores to itself when the node is full.
    // A Go build, test or lint step uses every core it can get, so the CPU
    // request is what decides how many such steps share a node: at 900m the
    // scheduler packed eight onto eight cores and each ran on about one core.
    // Memory stays at 1536Mi (an exact integer that reads the same as kubectl
    // prints it): 4 * 1536Mi is 6Gi of the 29Gi allocatable, so memory never
    // decides placement on these nodes.
    //
    // Measured from 20 concurrent step containers (`kubectl top pods -n buildkite
    // -l buildkite/plugin=k8s --containers`, 2026-09-03): CPU median 1527m, mean
    // 2136m; memory median 1135Mi, mean 1127Mi, max 2310Mi. Measured again on
    // 2026-09-24 with six greymatter-cli steps on one D8: the node at 102% CPU and
    // each step at about 1170m. These are scheduling floors; with no limit set a
    // step still bursts into whatever the node has spare.
    //
    // Override per step with resources-request-cpu / resources-request-memory, or
    // pass '' to opt a step out of having a request at all.
    BUILDKITE_PLUGIN_K8S_RESOURCES_REQUEST_CPU: '1750m',
    BUILDKITE_PLUGIN_K8S_RESOURCES_LIMIT_CPU: '',
    BUILDKITE_PLUGIN_K8S_RESOURCES_REQUEST_MEMORY: '1536Mi',
    BUILDKITE_PLUGIN_K8S_RESOURCES_LIMIT_MEMORY: '',
    BUILDKITE_PLUGIN_K8S_SERVICE_ACCOUNT_NAME: 'default',
    // Empty means the pod spec has no automountServiceAccountToken field.
    BUILDKITE_PLUGIN_K8S_AUTOMOUNT_SERVICE_ACCOUNT_TOKEN: '',
    BUILDKITE_PLUGIN_K8S_WORKDIR: std.join('/', [env.BUILDKITE_BUILD_PATH, buildSubPath]),
    BUILDKITE_PLUGIN_K8S_JOB_TTL_SECONDS_AFTER_FINISHED: '86400',
    BUILDKITE_PLUGIN_K8S_JOB_BACKOFF_LIMIT: '0',
    // record-step-usage. See stepUsageWrapper below.
    BUILDKITE_PLUGIN_K8S_RECORD_STEP_USAGE: 'true',
  } + agentEnv,

  // The agent writes each variable of the step env file as NAME="value", with the value
  // quoted as a Go string. Agent v4 also writes the names of some agent variables with no
  // `=` and no value. stepEnv keeps NAME="value" lines only, so a line of any other shape
  // does not stop the render.
  local isQuotedAssignment(l) =
    local kv = std.splitLimit(l, '=', 1);
    std.length(kv) == 2 && std.length(kv[1]) >= 2
    && std.startsWith(kv[1], '"') && std.endsWith(kv[1], '"'),

  // OpenTelemetry tracing. The hooks run with TRACEPARENT and TRACESTATE set to the
  // context of the hook span, and with the agent's OTEL_* exporter settings. traceEnv
  // gives the Job pod the exporter settings and that context:
  //  - The bootstrap init container reads its parent span from
  //    BUILDKITE_TRACING_TRACEPARENT and BUILDKITE_TRACING_TRACESTATE.
  //  - A command in the step container reads TRACEPARENT and TRACESTATE.
  //  - OTEL_RESOURCE_ATTRIBUTES names the Job pod and its node instead of the agent pod.
  // podEnv takes these variables from traceEnv only, so the Job pod has one copy of each.
  local tracing = std.get(agentEnv, 'BUILDKITE_OPENTELEMETRY_TRACING', '') == 'true',
  local traceContextVars = [
    'TRACEPARENT',
    'TRACESTATE',
    'BUILDKITE_TRACING_TRACEPARENT',
    'BUILDKITE_TRACING_TRACESTATE',
  ],
  local isTraceVar(name) =
    tracing && (std.member(traceContextVars, name) || std.startsWith(name, 'OTEL_')),
  local jobPodResourceAttrs = ['k8s.pod.name', 'k8s.node.name'],
  local resourceAttrs =
    std.join(',', [
      a
      for a in std.split(std.get(agentEnv, 'OTEL_RESOURCE_ATTRIBUTES', ''), ',')
      if a != '' && !std.member(jobPodResourceAttrs, std.splitLimit(a, '=', 1)[0])
    ] + [
      'k8s.pod.name=$(K8S_POD_NAME)',
      'k8s.node.name=$(K8S_NODE_NAME)',
    ]),
  local traceContext(name) =
    local v = std.get(agentEnv, name, '');
    if v != '' then [{ name: name, value: v }] else [],
  local traceEnv =
    if !tracing then []
    else
      [
        { name: f, value: agentEnv[f] }
        for f in std.objectFields(agentEnv)
        if std.startsWith(f, 'OTEL_') && f != 'OTEL_RESOURCE_ATTRIBUTES'
      ] + [
        { name: 'K8S_POD_NAME', valueFrom: { fieldRef: { fieldPath: 'metadata.name' } } },
        { name: 'K8S_NODE_NAME', valueFrom: { fieldRef: { fieldPath: 'spec.nodeName' } } },
        { name: 'OTEL_RESOURCE_ATTRIBUTES', value: resourceAttrs },
      ]
      + traceContext('TRACEPARENT')
      + traceContext('TRACESTATE')
      + (
        if std.get(agentEnv, 'TRACEPARENT', '') != '' then
          [{ name: 'BUILDKITE_TRACING_TRACEPARENT', value: agentEnv.TRACEPARENT }]
          + (
            if std.get(agentEnv, 'TRACESTATE', '') != ''
            then [{ name: 'BUILDKITE_TRACING_TRACESTATE', value: agentEnv.TRACESTATE }]
            else []
          )
        else
          traceContext('BUILDKITE_TRACING_TRACEPARENT')
          + traceContext('BUILDKITE_TRACING_TRACESTATE')
      ),

  local stepEnv =
    [
      {
        local kv = std.splitLimit(l, '=', 1),
        name: kv[0],
        value: std.parseJson(kv[1]),
      }
      for l in std.split(stepEnvFile, '\n')
      if l != '' && !std.startsWith(l, 'BUILDKITE') && isQuotedAssignment(l)
         && !isTraceVar(std.splitLimit(l, '=', 1)[0])
    ],

  // An agent v3 with no git-commit-verification setting exports
  // BUILDKITE_GIT_COMMIT_VERIFICATION as the empty string. A v4 bootstrap rejects the empty
  // value and fails the init container. podEnv drops the variable when it is empty, so a v3
  // bootstrap runs with no check and a v4 bootstrap uses its default, strict.
  local commitVerification = 'BUILDKITE_GIT_COMMIT_VERIFICATION',

  // hooks/environment sets BUILDKITE_SKIP_CHECKOUT=true on the agent, and the
  // agent's env reaches this file as agentEnv. podEnv drops every incoming
  // BUILDKITE_SKIP_CHECKOUT and appends a single BUILDKITE_SKIP_CHECKOUT=false,
  // so the bootstrap init container always checks out the repository.
  local skipCheckout = 'BUILDKITE_SKIP_CHECKOUT',

  local podEnv =
    stepEnv +
    [
      { name: f, value: env[f] }
      for f in std.objectFields(agentEnv)
      if std.startsWith(f, 'BUILDKITE') && f != skipCheckout
         && !(f == commitVerification && env[f] == '')
         && !isTraceVar(f)
    ] + traceEnv +
    [
      {
        name: 'BUILDKITE_AGENT_TOKEN',
        valueFrom: {
          secretKeyRef: if env.BUILDKITE_PLUGIN_K8S_DEFAULT_SECRET_NAME != ''
          then {
            name: env.BUILDKITE_PLUGIN_K8S_DEFAULT_SECRET_NAME,
            key: 'buildkite-agent-token',
          }
          else {
            name: env.BUILDKITE_PLUGIN_K8S_SECRET_NAME,
            key: env.BUILDKITE_PLUGIN_K8S_AGENT_TOKEN_SECRET_KEY,
          },
        },
      },
    ] + [
      {
        local kv = std.splitLimit(env[f], '=', 1),
        name: kv[0],
        value: kv[1],
      }
      for f in std.sort(std.objectFields(env), numberSuffix)
      if std.startsWith(f, 'BUILDKITE_PLUGIN_K8S_ENVIRONMENT_')
         && !std.startsWith(f, 'BUILDKITE_PLUGIN_K8S_ENVIRONMENT_FROM_SECRET')
         && std.splitLimit(env[f], '=', 1)[0] != skipCheckout
    ] + [
      {name: 'BUILDKITE_PLUGIN_K8S_IS_JOB', value: 'true'},
      {name: skipCheckout, value: 'false'},
    ],

  local secretEnv =
    [
      { secretRef: { name: env[f] } }
      for f in std.objectFields(env)
      if std.startsWith(f, 'BUILDKITE_PLUGIN_K8S_ENVIRONMENT_FROM_SECRET')
    ],

  local initSecretEnv =
    [
      { secretRef: { name: env[f] } }
      for f in std.objectFields(env)
      if std.startsWith(f, 'BUILDKITE_PLUGIN_K8S_INIT_ENVIRONMENT_FROM_SECRET')
    ],

  local labels = {
    'build/branch': labelValue(env.BUILDKITE_BRANCH),
    'build/pipeline': labelValue(env.BUILDKITE_PIPELINE_SLUG),
    'buildkite/plugin': 'k8s',
  },

  local annotations = {
    'build/commit': env.BUILDKITE_COMMIT,
    'build/creator': env.BUILDKITE_BUILD_CREATOR,
    'build/creator-email': env.BUILDKITE_BUILD_CREATOR_EMAIL,
    'build/id': env.BUILDKITE_BUILD_ID,
    'build/url': env.BUILDKITE_BUILD_URL,
    'build/number': env.BUILDKITE_BUILD_NUMBER,
    'build/organization': env.BUILDKITE_ORGANIZATION_SLUG,
    'build/repo': env.BUILDKITE_REPO,
    'build/source': env.BUILDKITE_SOURCE,
    'buildkite/agent-id': env.BUILDKITE_AGENT_ID,
    'buildkite/agent-name': env.BUILDKITE_AGENT_NAME,
    'buildkite/job-id': env.BUILDKITE_JOB_ID,
    'buildkite/step-id': env.BUILDKITE_STEP_ID,
    'buildkite/step-key': env.BUILDKITE_STEP_KEY,
    'job-name': jobName,
    [if std.objectHas(env, "BUILDKITE_BUILD_CREATOR_TEAMS") then 'build/creator-teams' else null]: env.BUILDKITE_BUILD_CREATOR_TEAMS,
  },

  local buildVolume =
    if env.BUILDKITE_PLUGIN_K8S_BUILD_PATH_PVC != ''
    then { persistentVolumeClaim: { claimName: env.BUILDKITE_PLUGIN_K8S_BUILD_PATH_PVC } }
    else if env.BUILDKITE_PLUGIN_K8S_BUILD_PATH_HOST_PATH != ''
    then { hostPath: { path: env.BUILDKITE_PLUGIN_K8S_BUILD_PATH_HOST_PATH, type: 'DirectoryOrCreate' } }
    else { emptyDir: {} }
  ,

  local gitMirrorsVolume =
    if env.BUILDKITE_PLUGIN_K8S_GIT_MIRRORS_HOST_PATH != ''
    then { hostPath: { path: env.BUILDKITE_PLUGIN_K8S_GIT_MIRRORS_HOST_PATH, type: 'DirectoryOrCreate' } }
    else { emptyDir: {} }
  ,

  local defaultSecretsMounts = {
    mount:
      if env.BUILDKITE_PLUGIN_K8S_DEFAULT_SECRET_NAME == '' then []
      else [{ mountPath: '/secrets/', name: 'default-secrets' }],
    volume:
      if env.BUILDKITE_PLUGIN_K8S_DEFAULT_SECRET_NAME == '' then []
      else [{
        name: 'default-secrets',
        secret: {
          defaultMode: 256,
          secretName: env.BUILDKITE_PLUGIN_K8S_DEFAULT_SECRET_NAME,
          items: [
            { key: 'git-credentials', path: 'git-credentials' },
            { key: 'ssh-key', path: 'ssh-key' },
          ],
        },
      }],
  },

  local gitCredentials = {
    mount:
      if env.BUILDKITE_PLUGIN_K8S_GIT_CREDENTIALS_SECRET_KEY == '' then []
      else [{ mountPath: '/secrets/git-credentials', name: 'git-credentials', subPath: 'git-credentials' }],
    volume:
      if env.BUILDKITE_PLUGIN_K8S_GIT_CREDENTIALS_SECRET_KEY == '' then []
      else [{
        name: 'git-credentials',
        secret: {
          defaultMode: 256,
          secretName:
            if env.BUILDKITE_PLUGIN_K8S_GIT_CREDENTIALS_SECRET_NAME != ''
            then env.BUILDKITE_PLUGIN_K8S_GIT_CREDENTIALS_SECRET_NAME
            else env.BUILDKITE_PLUGIN_K8S_SECRET_NAME,
          items: [{ key: env.BUILDKITE_PLUGIN_K8S_GIT_CREDENTIALS_SECRET_KEY, path: 'git-credentials' }],
        },
      }],
  },

  local gitSSH = {
    mount:
      if env.BUILDKITE_PLUGIN_K8S_GIT_SSH_SECRET_KEY == '' then []
      else [{ mountPath: '/secrets/ssh-key', name: 'git-ssh-key', subPath: 'ssh-key' }],
    volume:
      if env.BUILDKITE_PLUGIN_K8S_GIT_SSH_SECRET_KEY == '' then []
      else [{
        name: 'git-ssh-key',
        secret: {
          defaultMode: 256,
          secretName:
            if env.BUILDKITE_PLUGIN_K8S_GIT_SSH_SECRET_NAME != ''
            then env.BUILDKITE_PLUGIN_K8S_GIT_SSH_SECRET_NAME
            else env.BUILDKITE_PLUGIN_K8S_SECRET_NAME,
          items: [{ key: env.BUILDKITE_PLUGIN_K8S_GIT_SSH_SECRET_KEY, path: 'ssh-key' }],
        },
      }],
  },

  local hostPathMount = {
    local cfg =
      std.mapWithIndex(
        function(i, v) ['hostpath-' + i] + v,
        [
          std.splitLimit(env[f], ':', 1)
          for f in std.objectFields(env)
          if std.startsWith(f, 'BUILDKITE_PLUGIN_K8S_MOUNT_HOSTPATH')
             && env[f] != ''
        ]
      ),
    mount: [
      { name: c[0], mountPath: c[2] }
      for c in cfg
    ],
    volume: [
      { name: c[0], hostPath: { path: c[1], type: 'DirectoryOrCreate' } }
      for c in cfg
    ],
  },

  // mount-emptydir: each entry is <path>[:<sizeLimit>[:<name>]]. <path> is a mount path in the
  // step container. Each path gets its own emptyDir volume. <sizeLimit> sets the sizeLimit of the
  // volume. <name> sets the volume name. The default name is emptydir-<index>. The option is
  // BUILDKITE_PLUGIN_K8S_MOUNT_EMPTYDIR for a string, or BUILDKITE_PLUGIN_K8S_MOUNT_EMPTYDIR_<digits>
  // for each entry of an array. Other names with the same prefix are not entries.
  local emptyDirPrefix = 'BUILDKITE_PLUGIN_K8S_MOUNT_EMPTYDIR',
  local isEmptyDirVar(f) =
    local suffix = std.substr(f, std.length(emptyDirPrefix) + 1, std.length(f));
    f == emptyDirPrefix
    || (std.startsWith(f, emptyDirPrefix + '_') && suffix != ''
        && std.length([c for c in std.stringChars(suffix) if !std.member('0123456789', c)]) == 0),
  local emptyDirMount = {
    local cfg =
      std.mapWithIndex(
        function(i, p)
          local parts = std.split(p, ':');
          {
            path: parts[0],
            size: if std.length(parts) > 1 && parts[1] != '' then parts[1] else null,
            name: if std.length(parts) > 2 && parts[2] != '' then parts[2] else 'emptydir-' + i,
          },
        [
          env[f]
          for f in std.sort(std.objectFields(env), numberSuffix)
          if isEmptyDirVar(f) && env[f] != ''
        ]
      ),
    mount: [
      { name: c.name, mountPath: c.path }
      for c in cfg
    ],
    volume: [
      { name: c.name, emptyDir: if c.size == null then {} else { sizeLimit: c.size } }
      for c in cfg
    ],
  },

  // automount-service-account-token: sets automountServiceAccountToken in the pod spec. When the
  // option is not set, the pod spec has no such field.
  local automountServiceAccountToken =
    local set = std.toString(env.BUILDKITE_PLUGIN_K8S_AUTOMOUNT_SERVICE_ACCOUNT_TOKEN);
    local v = std.asciiLower(set);
    if v == '' then {}
    else if v == 'true' then { automountServiceAccountToken: true }
    else if v == 'false' then { automountServiceAccountToken: false }
    else error 'automount-service-account-token must be true or false, got: ' + set,

  local secretMount = {
    local cfg = [
      local parts = std.splitLimit(env[f], ':', 1);
      // Filter the array to only include parts that have two elements
      if std.length(parts) == 2 then
        parts
      else
        null
      for f in std.objectFields(env)
      if std.startsWith(f, 'BUILDKITE_PLUGIN_K8S_MOUNT_SECRET')
        && env[f] != ''
    ],
    local filteredCfg = [ c for c in cfg if c != null ],

    mount: [
      { name: c[0], mountPath: c[1] }
      for c in filteredCfg
    ],
    volume: [
      { name: c[0], secret: { secretName: c[0], defaultMode: std.parseInt(env.BUILDKITE_PLUGIN_K8S_MOUNT_SECRET_PERMISSIONS) } }
      for c in filteredCfg
    ]
  },

  local externalSecrets = {
    local cfg = [
      env[f]
      for f in std.objectFields(env)
      if std.startsWith(f, 'BUILDKITE_PLUGIN_K8S_EXTERNAL_SECRETS')
        && env[f] != ''
    ],

    mount: if std.length(cfg) > 0 then [
      { name: 'externalsecrets', mountPath: env.BUILDKITE_PLUGIN_K8S_MOUNT_PATH_EXTERNAL_SECRETS }
    ] else [],
    volume: if std.length(cfg) > 0 then [
      { name: 'externalsecrets', secret: { secretName: jobName, defaultMode: 256}, }
    ] else [],
  },


  local agentMount =
    if env.BUILDKITE_PLUGIN_K8S_MOUNT_BUILDKITE_AGENT == 'false'
    then []
    else [{
      name: 'buildkite-agent',
      mountPath: '/usr/local/bin/buildkite-agent',
      subPath: 'buildkite-agent',
    }],

  // record-step-usage: with BUILDKITE_COMMAND set, the step container runs
  // lib/step-usage-wrapper.sh. The wrapper takes the cgroup root, the
  // /proc cgroup file, and the step command as its positional parameters. `args`
  // holds the step command in both shapes. The wrapper runs the command in a
  // child `/bin/sh -c` and prints a gm-ci-usage line that hooks/command stores
  // in build meta-data. Any value other than false, in any letter case, turns
  // the wrapper on.
  local recordStepUsage =
    std.asciiLower(std.toString(env.BUILDKITE_PLUGIN_K8S_RECORD_STEP_USAGE)) != 'false',
  local stepUsageWrapper = importstr 'step-usage-wrapper.sh',

  local commandArgs =
    if env.BUILDKITE_COMMAND != '' && recordStepUsage then {
      command: ['/bin/sh', '-c', stepUsageWrapper, 'gm-ci-usage', '/sys/fs/cgroup', '/proc/self/cgroup'],
      args: [env.BUILDKITE_COMMAND],
    } else if env.BUILDKITE_COMMAND != '' then {
      command: ['/bin/sh', '-c'],
      args: [env.BUILDKITE_COMMAND],
    } else {
      command: [env[f] for f in std.sort(std.objectFields(env), numberSuffix) if std.startsWith(f, 'BUILDKITE_PLUGIN_K8S_ENTRYPOINT_')],
      args: [env[f] for f in std.sort(std.objectFields(env), numberSuffix) if std.startsWith(f, 'BUILDKITE_PLUGIN_K8S_COMMAND_')],
    },

  // The bootstrap init container fetches into the on-node git mirror and runs
  // ssh-keyscan: I/O bound, short lived, and nowhere near as hungry as a build.
  //
  // Deliberately not plugin options. A pod's effective scheduling request is
  // max(max(init requests), sum(container requests)) because init containers run
  // to completion before the step starts, so while these stay below the step
  // request they cost nothing in per-node capacity and there is nothing to tune.
  // Raising either above the step request would start reducing builder density.
  //
  // These are requests with no limits, so a large mirror fetch still bursts past
  // 256Mi rather than being OOM-killed. Do not add limits here without checking
  // the biggest repo the mirror serves.
  local initResources = {
    requests: {
      cpu: '100m',
      memory: '256Mi',
    },
  },

  local initContainers =
    if env.BUILDKITE_PLUGIN_K8S_INIT_IMAGE == '' then []
    else [{
      name: 'bootstrap',
      image: env.BUILDKITE_PLUGIN_K8S_INIT_IMAGE,
      // The init image comes from the node's image cache and is pulled only when
      // the node does not hold it. `always-pull` sets the step container alone.
      // Set explicitly because Kubernetes defaults an omitted policy on a
      // `:latest` image to Always, which contacts the registry for every job pod.
      // The buildkite-image-prepull DaemonSet in build-system pulls the agent
      // image onto every builder node, and
      // `kubectl rollout restart daemonset/buildkite-image-prepull` re-pulls it.
      imagePullPolicy: 'IfNotPresent',

      // No --experiment=git-mirrors here. git-mirrors was promoted out of
      // experiment status in agent v3.47.0 (buildkite/agent#2032), so the name now
      // lands in the agent's `Promoted` map: passing it is not an error, but
      // EnableWithWarnings logs "The git-mirrors experiment has been promoted to a
      // stable feature ... you can safely remove the --experiment git-mirrors flag"
      // on every single job. Mirroring is unaffected by the removal because the
      // only gate on it is a non-empty --git-mirrors-path (internal/job/checkout.go
      // checks `GitMirrorsPath != "" && Repository != ""`, with no experiment
      // check), and that flag is still passed below.
      //
      // Note for the next upstream merge: upstream still passes the flag on main as
      // of v1.3.6, so this is a deliberate fork delta and the merge will keep
      // wanting to re-add it. It is safe to keep dropping it. The narrower reason
      // is the per-job warning, not removal -- the --experiment flag itself still
      // exists in agent v4, only the git-mirrors value stopped being an experiment.
      //
      // --phases=checkout runs the checkout phase alone. podEnv carries the
      // agent's BUILDKITE_PLUGINS, and without this flag the bootstrap clones
      // every plugin the step names and runs their hooks inside the pod. With
      // the plugin phase skipped no plugin is loaded, so no plugin hook runs.
      // The bootstrap still runs the global environment hook, and the checkout
      // phase still runs the global pre-checkout, checkout and post-checkout
      // hooks and the repository's local post-checkout hook. The command phase
      // is skipped too, so the bootstrap runs no command, no pre-exit hook and
      // no artifact upload, and needs no --command.
      args: ['bootstrap', '--phases=checkout', '--git-mirrors-path=/git-mirrors', '--ssh-keyscan'],
      env: podEnv,
      envFrom: initSecretEnv,
      resources: initResources,
      volumeMounts: [
        { mountPath: env.BUILDKITE_BUILD_PATH, name: 'build' },
        { mountPath: '/git-mirrors', name: 'git-mirrors' },
        { mountPath: '/local', name: 'buildkite-agent' },
      ] + gitCredentials.mount + gitSSH.mount + defaultSecretsMounts.mount,
    }],

  // Where the job pod is allowed to run. Each node pool in the build cluster carries
  // the label and the NoSchedule taint `greymatter.io/build-system=<pool>`, so a pod
  // needs both the nodeSelector and the toleration for its pool.
  local poolPlacement(pool) = {
    nodeSelector: { 'greymatter.io/build-system': pool },
    tolerations: [{
      key: 'greymatter.io/build-system',
      operator: 'Equal',
      value: pool,
      effect: 'NoSchedule',
    }],
  },

  // The queue the agent serves decides the pool and the CPU architecture, so a step's
  // `agents: { queue: ... }` is the single place that chooses where its job runs. The
  // agent pod's own nodeSelector, tolerations and affinity are not consulted: an agent
  // for the arm64 queue can run on an amd64 node and its jobs still land on arm64
  // builders. Every job runs on the builder pool: the `agent_pool` nodes are sized for
  // the agent pods and the pipeline-upload steps they run in place, not for job pods,
  // so the `k8s-agent` queue and any queue not listed here get an amd64 builder.
  local queuePlacement = {
    'k8s-amd64': poolPlacement('builders') { nodeSelector+: { 'kubernetes.io/arch': 'amd64' } },
    'k8s-arm64': poolPlacement('builders') { nodeSelector+: { 'kubernetes.io/arch': 'arm64' } },
  },
  local placement =
    if std.objectHas(queuePlacement, env.BUILDKITE_AGENT_META_DATA_QUEUE)
    then queuePlacement[env.BUILDKITE_AGENT_META_DATA_QUEUE]
    else queuePlacement['k8s-amd64'],

  local deadline = std.parseInt(env.BUILDKITE_TIMEOUT) * 60,

  // The configured secret plus the Nexus secret, de-duplicated. Kubernetes tries every listed
  // secret against the registry, so a pipeline that names a different secret still pulls the
  // Nexus init image. Setting image-pull-secret to '' attaches no secret, for public images.
  local pullSecretNames =
    if env.BUILDKITE_PLUGIN_K8S_IMAGE_PULL_SECRET == '' then []
    else std.set([env.BUILDKITE_PLUGIN_K8S_IMAGE_PULL_SECRET, 'nexus-agent-pull-secret']),
  local imagePullSecrets = [{name: n} for n in pullSecretNames],


  local runAsUser =
    if env.BUILDKITE_PLUGIN_K8S_RUN_AS_USER == '' then {}
    else
      {runAsUser: std.parseInt(env.BUILDKITE_PLUGIN_K8S_RUN_AS_USER)},

  local runAsGroup =
    if env.BUILDKITE_PLUGIN_K8S_RUN_AS_GROUP == '' then {}
    else
      {runAsGroup: std.parseInt(env.BUILDKITE_PLUGIN_K8S_RUN_AS_GROUP)},

  apiVersion: 'batch/v1',
  kind: 'Job',
  metadata: {
    name: jobName,
    labels: labels,
    annotations: annotations,
  },
  spec: {
    backoffLimit: std.parseInt(env.BUILDKITE_PLUGIN_K8S_JOB_BACKOFF_LIMIT),
    activeDeadlineSeconds: deadline,
    completions: 1,
    ttlSecondsAfterFinished: std.parseInt(env.BUILDKITE_PLUGIN_K8S_JOB_TTL_SECONDS_AFTER_FINISHED),
    template: {
      metadata: {
        labels: labels,
        # Take all the same annotations as the job itself on the pod, but also add the istio inject false annotation
        # Istio gets in the way of many jobs
        # Mark Pod as NOT safe to evict for ClusterAutoscaler during cluster scale up/down.
        annotations: annotations {
          'sidecar.istio.io/inject': 'false',
          'cluster-autoscaler.kubernetes.io/safe-to-evict': 'false'
        },
      },
      spec: {
        nodeSelector: placement.nodeSelector,
        tolerations: placement.tolerations,
        activeDeadlineSeconds: deadline,
        restartPolicy: 'Never',
        serviceAccountName: env.BUILDKITE_PLUGIN_K8S_SERVICE_ACCOUNT_NAME,
        initContainers: initContainers,
        imagePullSecrets: imagePullSecrets,
        securityContext: {}
        + runAsGroup + runAsUser,
        containers: [
          {
            name: 'step',
            image: env.BUILDKITE_PLUGIN_K8S_IMAGE,
            imagePullPolicy: if env.BUILDKITE_PLUGIN_K8S_ALWAYS_PULL == 'true' then 'Always' else 'IfNotPresent',
            env: podEnv,
            envFrom: secretEnv,
            securityContext: {
              privileged: std.asciiLower(env.BUILDKITE_PLUGIN_K8S_PRIVILEGED) == 'true',
            },
            resources: {
              requests:
                (if env.BUILDKITE_PLUGIN_K8S_RESOURCES_REQUEST_CPU != '' then
                   { cpu: env.BUILDKITE_PLUGIN_K8S_RESOURCES_REQUEST_CPU }
                 else {})
                +
                (if env.BUILDKITE_PLUGIN_K8S_RESOURCES_REQUEST_MEMORY != '' then
                   { memory: env.BUILDKITE_PLUGIN_K8S_RESOURCES_REQUEST_MEMORY }
                 else {}),
              limits:
                (if env.BUILDKITE_PLUGIN_K8S_RESOURCES_LIMIT_CPU != '' then
                   { cpu: env.BUILDKITE_PLUGIN_K8S_RESOURCES_LIMIT_CPU }
                 else {})
                +
                (if env.BUILDKITE_PLUGIN_K8S_RESOURCES_LIMIT_MEMORY != '' then
                   { memory: env.BUILDKITE_PLUGIN_K8S_RESOURCES_LIMIT_MEMORY }
                 else {}),
            },
            volumeMounts: [
              { mountPath: env.BUILDKITE_PLUGIN_K8S_WORKDIR, name: 'build', subPath: buildSubPath },
              { mountPath: '/build', name: 'build', subPath: buildSubPath },
              { mountPath: '/git-mirrors', name: 'git-mirrors' },
            ] + secretMount.mount + externalSecrets.mount + hostPathMount.mount + emptyDirMount.mount
            + agentMount,
            workingDir: '/build',
          } + commandArgs,
        ],
        volumes: [
          { name: 'build' } + buildVolume,
          { name: 'git-mirrors' } + gitMirrorsVolume,
          { name: 'buildkite-agent', emptyDir: {} },
        ] + gitCredentials.volume + gitSSH.volume + secretMount.volume + externalSecrets.volume + hostPathMount.volume + emptyDirMount.volume + defaultSecretsMounts.volume,
      } + automountServiceAccountToken,
    },
  },
})
