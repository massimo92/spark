# Hermes in an OpenShell sandbox that Spark manages: a pinned image, its own
# main process, its own network rules and the Hermes sign-in.
#
# Installations made with NemoHermes keep their sandbox until
# "spark ws setup --migrate-hermes"; the "legacy" functions serve them.

workspace_hermes_phase() {
  openshell sandbox list -o json 2>/dev/null |
    jq -r --arg name "${1:-$WORKSPACE_HERMES_SANDBOX}" '[.[]? | select(.name == $name) | .phase][0] // empty'
}

workspace_hermes_container_name() {
  command -v docker >/dev/null 2>&1 || return 1
  local name
  name=$(docker ps -a --filter "label=openshell.ai/sandbox-name=${1:-$WORKSPACE_HERMES_SANDBOX}" \
    --format '{{.Names}}' 2>/dev/null | head -n 1)
  [[ -n "$name" ]] && printf '%s\n' "$name"
}

workspace_hermes_running_container_name() {
  local container
  container=$(workspace_hermes_container_name "${1:-$(workspace_hermes_active_sandbox)}") || return 1
  docker ps --format '{{.Names}}' 2>/dev/null | grep -Fx "$container"
}

# True while the only Hermes on this machine is the one that NemoHermes made.
workspace_hermes_legacy() {
  workspace_hermes_container_name "$WORKSPACE_HERMES_LEGACY_SANDBOX" >/dev/null &&
    ! workspace_hermes_container_name >/dev/null
}

workspace_hermes_active_sandbox() {
  if workspace_hermes_legacy; then
    printf '%s\n' "$WORKSPACE_HERMES_LEGACY_SANDBOX"
  else
    printf '%s\n' "$WORKSPACE_HERMES_SANDBOX"
  fi
}

# Image variables do not reach sandbox processes, so set them on every command.
workspace_hermes_env() {
  printf '%s\n' HERMES_HOME=/sandbox/.hermes HOME=/sandbox \
    PATH=/opt/hermes/bin:/opt/hermes/.venv/bin:/usr/local/bin:/usr/bin:/bin
}

# Run a command in the sandbox in use, which is the NemoHermes one before the
# migration. --stdin passes the input of the caller.
workspace_hermes_exec() {
  local timeout=60 use_stdin=0 line sandbox
  local env_args=()
  while [[ "${1:-}" == --* ]]; do
    case "$1" in
      --timeout) timeout="$2"; shift 2 ;;
      --stdin) use_stdin=1; shift ;;
      --) shift; break ;;
      *) return 2 ;;
    esac
  done
  while IFS= read -r line; do env_args+=("$line"); done < <(workspace_hermes_env)
  sandbox=$(workspace_hermes_active_sandbox)
  if [[ "$use_stdin" == "1" ]]; then
    openshell sandbox exec -n "$sandbox" --no-tty --timeout "$timeout" -- env "${env_args[@]}" "$@"
  else
    openshell sandbox exec -n "$sandbox" --no-tty --timeout "$timeout" -- env "${env_args[@]}" "$@" </dev/null
  fi
}

# --- OpenShell ---------------------------------------------------------------

# An OpenShell upgrade can renew the gateway CA. The client certificate that the
# CLI registered for the gateway is a copy, so register the gateway again.
workspace_refresh_openshell_client_cert() {
  local tls="${XDG_STATE_HOME:-${HOME}/.local/state}/nemoclaw/openshell-docker-gateway/tls"
  local registered="${XDG_CONFIG_HOME:-${HOME}/.config}/openshell/gateways/nemoclaw" endpoint saved
  [[ -f "${tls}/ca.crt" && -f "${registered}/mtls/ca.crt" ]] || return 0
  cmp -s "${tls}/ca.crt" "${registered}/mtls/ca.crt" && return 0
  endpoint=$(jq -r '.gateway_endpoint // empty' "${registered}/metadata.json" 2>/dev/null) || return 1
  [[ "$endpoint" == https://127.0.0.1:* ]] || return 1
  warn "Renewing the OpenShell client certificate"
  saved=$(mktemp -d) && cp -Rp "$registered" "${saved}/nemoclaw" || return 1
  if openshell gateway remove nemoclaw >/dev/null 2>&1 &&
    OPENSHELL_LOCAL_TLS_DIR="$tls" openshell gateway add "$endpoint" --local --name nemoclaw >/dev/null 2>&1 &&
    cmp -s "${tls}/ca.crt" "${registered}/mtls/ca.crt"; then
    rm -rf "$saved"
    return 0
  fi
  [[ -d "$registered" ]] || cp -Rp "${saved}/nemoclaw" "$registered"
  rm -rf "$saved"
  return 1
}

workspace_openshell_ready() {
  command -v openshell >/dev/null 2>&1 && openshell sandbox list -o json >/dev/null 2>&1
}

# A working OpenShell is kept as it is. Else install the pinned release with its
# own installer, which adds a user service and registers the local gateway.
workspace_ensure_openshell() {
  local installer
  workspace_refresh_openshell_client_cert || warn "Could not renew the OpenShell client certificate"
  workspace_openshell_ready && return 0
  if command -v openshell >/dev/null 2>&1; then
    systemctl --user start nemoclaw-openshell-gateway.service >/dev/null 2>&1 ||
      systemctl --user start openshell-gateway.service >/dev/null 2>&1 || true
    workspace_openshell_ready && return 0
  fi
  [[ "$SPARK_OS" == "Linux" ]] || { err "OpenShell is not working; install it first"; return 1; }
  warn "Installing OpenShell ${WORKSPACE_OPENSHELL_VERSION}"
  installer=$(mktemp) || return 1
  if ! curl -fsSL --max-time 60 -o "$installer" \
    "https://raw.githubusercontent.com/NVIDIA/OpenShell/v${WORKSPACE_OPENSHELL_VERSION}/install.sh" ||
    [[ "$(shasum -a 256 "$installer" | awk '{print $1}')" != "$WORKSPACE_OPENSHELL_INSTALLER_SHA256" ]]; then
    rm -f "$installer"
    err "Could not get the OpenShell installer, or it is not the expected one"
    return 1
  fi
  OPENSHELL_VERSION="v${WORKSPACE_OPENSHELL_VERSION}" sh "$installer"
  local rc=$?
  rm -f "$installer"
  hash -r
  [[ "$rc" -eq 0 ]] && workspace_openshell_ready
}

# --- Image -------------------------------------------------------------------

workspace_hermes_write_image_context() {
  local dir="$1"
  mkdir -p "$dir/web-spark-ddgs" || return 1
  cat > "$dir/Dockerfile" <<EOF
FROM ${WORKSPACE_HERMES_BASE_IMAGE}
USER root
RUN apt-get update && apt-get install -y --no-install-recommends curl iproute2 jq nftables && rm -rf /var/lib/apt/lists/*
RUN groupadd --gid 1500 sandbox && useradd --uid 1500 --gid sandbox --home-dir /sandbox --no-create-home sandbox && install -d -o sandbox -g sandbox /sandbox /sandbox/.hermes
COPY spark-hermes-start /usr/local/bin/spark-hermes-start
COPY web-spark-ddgs /opt/spark/plugins/web-spark-ddgs
RUN chmod 755 /usr/local/bin/spark-hermes-start && chmod -R a+rX /opt/spark
ENV HERMES_HOME=/sandbox/.hermes HOME=/sandbox
WORKDIR /sandbox
USER sandbox
EOF
  cat > "$dir/spark-hermes-start" <<'EOF'
#!/bin/sh
# Main process of the sandbox. It must not end: OpenShell never starts a main
# process again, so it restarts Hermes itself.
export HERMES_HOME=/sandbox/.hermes HOME=/sandbox XDG_RUNTIME_DIR=/tmp/hermes-runtime
export HERMES_WRITE_SAFE_ROOT=/sandbox HERMES_WEB_DIST=/opt/hermes/hermes_cli/web_dist
export HERMES_TUI_DIR=/opt/hermes/ui-tui PATH="/opt/hermes/bin:/opt/hermes/.venv/bin:$PATH"
export API_SERVER_ENABLED=true API_SERVER_HOST=127.0.0.1 API_SERVER_PORT="$2"
dashboard_port="$1"
# A sandbox that gets the data of another one waits until Spark has copied it.
if [ "${3:-}" = hold ]; then
  while [ ! -e /sandbox/.spark-released ]; do sleep 1; done
fi
mkdir -p "$HERMES_HOME/logs" "$HERMES_HOME/plugins" "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
grep -q '^API_SERVER_KEY=' "$HERMES_HOME/.env" 2>/dev/null ||
  (umask 077; printf 'API_SERVER_KEY=%s\n' "$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')" >>"$HERMES_HOME/.env")
rm -rf "$HERMES_HOME/plugins/web-spark-ddgs"
cp -R /opt/spark/plugins/web-spark-ddgs "$HERMES_HOME/plugins/"

keep() {
  name="$1"
  shift
  while :; do
    "$@" >>"$HERMES_HOME/logs/spark-$name.log" 2>&1 &
    echo "$!" >"/tmp/spark-$name.pid"
    wait "$!"
    sleep 3
  done
}

keep gateway hermes gateway run --replace --no-supervise &
keep dashboard hermes dashboard --host 127.0.0.1 --port "$dashboard_port" --no-open --skip-build &
wait
EOF
  cat > "$dir/web-spark-ddgs/plugin.yaml" <<'EOF'
name: web-spark-ddgs
version: 2.0.0
description: Spark-managed search that only uses DuckDuckGo
author: Spark
manifest_version: 1
kind: backend
provides_web_providers:
  - ddgs
EOF
  # Hermes searches in a child process, so replace the function that starts it.
  cat > "$dir/web-spark-ddgs/__init__.py" <<'EOF'
from ddgs import DDGS
import plugins.web.ddgs.provider as upstream


def _duckduckgo_search(query, safe_limit):
    results = []
    with DDGS(timeout=10) as client:
        for index, hit in enumerate(
            client.text(query, max_results=safe_limit, backend="duckduckgo")
        ):
            if index >= safe_limit:
                break
            results.append({
                "title": str(hit.get("title", "")),
                "url": str(hit.get("href") or hit.get("url") or ""),
                "description": str(hit.get("body", "")),
                "position": index + 1,
            })
    return results


def register(ctx):
    upstream._run_ddgs_search_bounded = _duckduckgo_search
    ctx.register_web_search_provider(upstream.DDGSWebSearchProvider())
EOF
}

# The tag changes with the Hermes release and with anything Spark adds to it.
workspace_hermes_image_tag() {
  local dir digest
  dir=$(mktemp -d) || return 1
  workspace_hermes_write_image_context "$dir" || return 1
  digest=$(cd "$dir" && cat Dockerfile spark-hermes-start web-spark-ddgs/* | shasum -a 256 | cut -c1-12)
  rm -rf "$dir"
  [[ -n "$digest" ]] || return 1
  printf 'spark-hermes:%s-%s\n' "$WORKSPACE_HERMES_RELEASE" "$digest"
}

workspace_hermes_build_image() {
  local tag dir rc=0
  tag=$(workspace_hermes_image_tag) || return 1
  docker image inspect "$tag" >/dev/null 2>&1 && return 0
  warn "Building the Hermes ${WORKSPACE_HERMES_RELEASE} image; the first time takes several minutes"
  dir=$(mktemp -d) || return 1
  workspace_hermes_write_image_context "$dir" &&
    docker build -q -t "$tag" "$dir" >/dev/null || rc=1
  rm -rf "$dir"
  return "$rc"
}

# Docker keeps the ID of the image in the container, not always its tag.
workspace_hermes_sandbox_image() {
  local container id
  container=$(workspace_hermes_container_name) || return 1
  id=$(docker inspect --format '{{.Image}}' "$container" 2>/dev/null) || return 1
  docker image inspect --format '{{range .RepoTags}}{{println .}}{{end}}' "$id" 2>/dev/null |
    grep -m 1 '^spark-hermes:'
}

workspace_hermes_image_current() {
  local container current expected
  container=$(workspace_hermes_container_name) || return 1
  current=$(docker inspect --format '{{.Image}}' "$container" 2>/dev/null) || return 1
  expected=$(docker image inspect --format '{{.Id}}' "$(workspace_hermes_image_tag)" 2>/dev/null) || return 1
  [[ "$current" == "$expected" ]]
}

# --- Network rules -----------------------------------------------------------

# Rules for web search. Task managers add their own with "policy update".
workspace_hermes_web_rules() {
  cat <<'EOF'
{
  "spark-hermes-ddg": {
    "name": "spark-hermes-ddg",
    "binaries": [{"path": "/opt/hermes/.venv/bin/python*"}, {"path": "/opt/hermes/tools/python-*/bin/python3*"}],
    "endpoints": [{"host": "html.duckduckgo.com", "port": 443, "protocol": "rest", "enforcement": "enforce",
      "rules": [{"allow": {"method": "POST", "path": "/html/"}}, {"allow": {"method": "POST", "path": "/html/**"}}]}]
  },
  "spark-tavily-api": {
    "name": "spark-tavily-api",
    "binaries": [{"path": "/opt/hermes/.venv/bin/python*"}, {"path": "/opt/hermes/tools/python-*/bin/python3*"}],
    "endpoints": [{"host": "api.tavily.com", "port": 443, "protocol": "rest", "enforcement": "enforce",
      "rules": [{"allow": {"method": "POST", "path": "/search"}}, {"allow": {"method": "POST", "path": "/extract"}}]}]
  }
}
EOF
}

workspace_hermes_base_policy() {
  local rules
  rules=$(workspace_hermes_web_rules) || return 1
  jq -n --argjson rules "$rules" '{
    version: 1,
    filesystem_policy: {
      include_workdir: true,
      read_only: ["/usr", "/lib", "/etc", "/opt/hermes", "/opt/spark", "/proc", "/dev/urandom"],
      read_write: ["/sandbox", "/tmp", "/var/tmp", "/dev/null", "/dev/pts"]
    },
    landlock: {compatibility: "best_effort"},
    process: {run_as_user: "sandbox", run_as_group: "sandbox"},
    network_policies: $rules
  }'
}

workspace_hermes_sandbox_policy_ready() {
  local policy
  command -v jq >/dev/null 2>&1 || return 1
  policy=$(openshell policy get "$WORKSPACE_HERMES_SANDBOX" --base -o json 2>/dev/null) || return 1
  printf '%s\n' "$policy" | jq -e '
    ((.policy.filesystem_policy.read_write // []) | index("/var/tmp")) != null and
    ((.policy.network_policies["spark-hermes-ddg"].endpoints // []) |
      any(.host == "html.duckduckgo.com" and .port == 443 and .protocol == "rest")) and
    ((.policy.network_policies["spark-tavily-api"].endpoints // []) |
      any(.host == "api.tavily.com" and .port == 443 and .protocol == "rest" and
        ([.rules[]?.allow.path] | contains(["/search", "/extract"]))))
  ' >/dev/null 2>&1
}

workspace_reconcile_hermes_sandbox_policy() {
  local policy_file rules rc=0
  command -v jq >/dev/null 2>&1 || return 1
  workspace_hermes_sandbox_policy_ready && return 0
  rules=$(workspace_hermes_web_rules) || return 1
  policy_file=$(mktemp "${TMPDIR:-/tmp}/spark-hermes-policy.XXXXXX") || return 1
  if ! openshell policy get "$WORKSPACE_HERMES_SANDBOX" --base -o json 2>/dev/null |
    jq --argjson rules "$rules" '
      .policy
      | .filesystem_policy.read_write =
          (((.filesystem_policy.read_write // []) + ["/var/tmp"]) | unique)
      | .network_policies = ((.network_policies // {}) + $rules)
    ' > "$policy_file"; then
    rc=1
  elif ! openshell policy set "$WORKSPACE_HERMES_SANDBOX" --policy "$policy_file" --wait >/dev/null 2>&1; then
    rc=1
  fi
  rm -f "$policy_file"
  [[ "$rc" -eq 0 ]] && workspace_hermes_sandbox_policy_ready
}

# --- Model route -------------------------------------------------------------

workspace_hermes_inference_base_url() {
  local base_url
  base_url=$(workspace_read_env HERMES_LITELLM_BASE_URL 2>/dev/null || true)
  [[ -n "$base_url" ]] || base_url="http://host.openshell.internal:${GATEWAY_PORT}/v1"
  case "$base_url" in
    "http://127.0.0.1:${GATEWAY_PORT}"*)
      base_url="http://host.openshell.internal:${GATEWAY_PORT}${base_url#http://127.0.0.1:"${GATEWAY_PORT}"}" ;;
    "http://localhost:${GATEWAY_PORT}"*)
      base_url="http://host.openshell.internal:${GATEWAY_PORT}${base_url#http://localhost:"${GATEWAY_PORT}"}" ;;
  esac
  printf '%s\n' "$base_url"
}

# OpenShell keeps the model key: Hermes only talks to inference.local.
workspace_hermes_ensure_inference_provider() {
  local base_url key="" exists=0
  base_url=$(workspace_hermes_inference_base_url)
  case "$base_url" in
    "http://host.openshell.internal:$(gateway_configured_port)/v1"*) key=$(gateway_managed_client_key) || return 1 ;;
    *) key=$(workspace_read_env COMPATIBLE_API_KEY 2>/dev/null || true) ;;
  esac
  [[ -n "$key" ]] || { err 'Compatible API key missing'; return 1; }
  ! openshell provider list 2>/dev/null | grep -Eq "^${WORKSPACE_HERMES_INFERENCE_PROVIDER}[[:space:]]" || exists=1
  # The key goes in the environment, never as an argument.
  if [[ "$exists" == "1" ]]; then
    COMPATIBLE_API_KEY="$key" openshell provider update "$WORKSPACE_HERMES_INFERENCE_PROVIDER" \
      --credential COMPATIBLE_API_KEY --config "OPENAI_BASE_URL=${base_url}" >/dev/null 2>&1
  else
    COMPATIBLE_API_KEY="$key" openshell provider create --name "$WORKSPACE_HERMES_INFERENCE_PROVIDER" \
      --type openai --credential COMPATIBLE_API_KEY --config "OPENAI_BASE_URL=${base_url}" >/dev/null 2>&1
  fi
}

workspace_hermes_set_inference_route() {
  openshell inference set --provider "$WORKSPACE_HERMES_INFERENCE_PROVIDER" --model "$1" \
    --timeout 300 --no-verify >/dev/null 2>&1
}

workspace_hermes_inference_route_ready() {
  local model out
  model=$(workspace_read_env HERMES_MODEL 2>/dev/null || true)
  [[ -n "$model" ]] || return 1
  out=$(openshell inference get 2>/dev/null | sed $'s/\033\\[[0-9;]*m//g')
  [[ "$out" == *"$WORKSPACE_HERMES_INFERENCE_PROVIDER"* && "$out" == *"$model"* ]]
}

# --- Settings ----------------------------------------------------------------

workspace_hermes_config_json() {
  workspace_hermes_exec --timeout 20 -- /opt/hermes/.venv/bin/python -c '
import json, pathlib, yaml
path = pathlib.Path("/sandbox/.hermes/config.yaml")
print(json.dumps((yaml.safe_load(path.read_text()) if path.exists() else None) or {}))
'
}

# Arguments are pairs of dotted key and JSON value; null removes the key.
workspace_hermes_config_set() {
  workspace_hermes_exec --timeout 30 -- /opt/hermes/.venv/bin/python -c '
import json, os, pathlib, sys, yaml
path = pathlib.Path("/sandbox/.hermes/config.yaml")
data = (yaml.safe_load(path.read_text()) if path.exists() else None) or {}
for key, raw in zip(sys.argv[1::2], sys.argv[2::2]):
    value = json.loads(raw)
    node = data
    parts = key.split(".")
    for part in parts[:-1]:
        if not isinstance(node.get(part), dict):
            node[part] = {}
        node = node[part]
    if value is None:
        node.pop(parts[-1], None)
    else:
        node[parts[-1]] = value
temp = path.with_name(".config.yaml.spark")
temp.write_text(yaml.safe_dump(data, sort_keys=False, allow_unicode=True))
os.chmod(temp, 0o600)
os.replace(temp, path)
' "$@" >/dev/null
}

workspace_hermes_json_string() {
  jq -n --arg value "$1" '$value'
}

workspace_hermes_config_model_ready() {
  local expected="${1:-}"
  [[ -n "$expected" ]] || expected=$(workspace_read_env HERMES_MODEL 2>/dev/null || true)
  [[ -n "$expected" ]] || return 1
  workspace_hermes_config_json 2>/dev/null |
    jq -e --arg model "$expected" '.model.default == $model and .model.base_url == "https://inference.local/v1"' \
    >/dev/null 2>&1
}

# The reasoning effort in this Hermes config, as JSON, or nothing if Hermes would
# not accept it. A new Hermes has none, so a valid one is a choice of the user.
workspace_hermes_reasoning_effort() {
  jq -c '.agent.reasoning_effort
    | select(if type == "object" then .enabled == false or (.effort // "") != ""
      else tostring | ascii_downcase | gsub("^\\s+|\\s+$"; "") as $effort
        | ["none", "false", "disabled", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent"]
        | index($effort) != null end)' <<< "$1" 2>/dev/null
}

workspace_hermes_runtime_config_ready() {
  local max_tokens context model max_len current
  max_tokens=$(workspace_read_env HERMES_MAX_TOKENS 2>/dev/null || true)
  context=$(workspace_read_env HERMES_CONTEXT_LENGTH 2>/dev/null || true)
  [[ "$max_tokens" =~ ^[1-9][0-9]*$ ]] || return 1
  [[ "$context" =~ ^[1-9][0-9]*$ ]] || return 1
  if [[ "$BACKEND" == "vllm" ]]; then
    model=$(workspace_read_env HERMES_MODEL 2>/dev/null || true)
    [[ "$model" == "main" ]] && model=$(workspace_main_model 2>/dev/null || true)
    max_len=$(workspace_model_context_limit "$model" 2>/dev/null || true)
    [[ "$max_len" =~ ^[1-9][0-9]*$ && "$context" -le "$max_len" ]] || return 1
  fi
  current=$(workspace_hermes_config_json 2>/dev/null) || return 1
  [[ -n "$(workspace_hermes_reasoning_effort "$current")" ]] || return 1
  jq -e --argjson max "$max_tokens" --argjson context "$context" '
    .model.max_tokens == $max and .model.context_length == $context' <<< "$current" >/dev/null 2>&1
}

workspace_configure_hermes_runtime() {
  local physical_model="${1:-}" max_tokens context reasoning model expected_context current
  max_tokens=$(workspace_read_env HERMES_MAX_TOKENS 2>/dev/null || true)
  context=$(workspace_read_env HERMES_CONTEXT_LENGTH 2>/dev/null || true)
  [[ "$max_tokens" =~ ^[1-9][0-9]*$ ]] || max_tokens="$WORKSPACE_HERMES_MAX_TOKENS_DEFAULT"
  if [[ "$BACKEND" == "vllm" ]]; then
    model="$physical_model"
    [[ -n "$model" ]] || model=$(workspace_read_env HERMES_MODEL 2>/dev/null || true)
    [[ "$model" == "main" ]] && model=$(workspace_main_model 2>/dev/null || true)
    expected_context=$(workspace_hermes_context_for_model "$model" 2>/dev/null || true)
    [[ "$expected_context" =~ ^[1-9][0-9]*$ ]] || return 1
    context="$expected_context"
  else
    [[ "$context" =~ ^[1-9][0-9]*$ ]] || context="$WORKSPACE_HERMES_CONTEXT_DEFAULT"
  fi
  # Off by default, because reasoning uses up the short output limit. Some models
  # cannot turn it off, so Spark keeps a valid effort that Hermes already has.
  current=$(workspace_hermes_config_json) || return 1
  reasoning=$(workspace_hermes_reasoning_effort "$current" || true)
  [[ -n "$reasoning" ]] || reasoning=$(workspace_hermes_json_string "$WORKSPACE_HERMES_REASONING_EFFORT_DEFAULT")
  # Hermes deletes idle chats when it starts unless this is off.
  workspace_hermes_config_set \
    model.max_tokens "$max_tokens" \
    model.context_length "$context" \
    agent.reasoning_effort "$reasoning" \
    sessions.auto_prune false &&
    workspace_set_env_key HERMES_CONTEXT_LENGTH "$context" &&
    workspace_configure_hermes_cli_toolsets
}

# The model itself: always through inference.local, with a placeholder key.
workspace_configure_hermes_model() {
  workspace_hermes_config_set \
    model.provider '"custom"' \
    model.base_url '"https://inference.local/v1"' \
    model.api_key '"openshell"' \
    model.default "$(workspace_hermes_json_string "$1")"
}

# inference.local answers every request with the model of its route, whatever
# model Hermes asks for. To choose others, Hermes calls LiteLLM by its address:
# only these paths, and OpenShell puts in the key, which Hermes never sees.
workspace_hermes_models_attached() {
  openshell sandbox provider list "$WORKSPACE_HERMES_SANDBOX" 2>/dev/null |
    grep -Eq "^${WORKSPACE_HERMES_MODELS_PROVIDER}[[:space:]]"
}

workspace_hermes_models_stored() {
  openshell provider list 2>/dev/null | grep -Eq "^${WORKSPACE_HERMES_MODELS_PROVIDER}[[:space:]]"
}

workspace_hermes_models_profile() {
  local port="$1" type="${WORKSPACE_HERMES_MODELS_PROVIDER}-v1" dir rc=0
  ! openshell provider profile export "$type" >/dev/null 2>&1 || return 0
  dir=$(mktemp -d) || return 1
  cat > "${dir}/profile.yaml" <<EOF
id: ${type}
display_name: Spark models
description: LiteLLM models of this machine, chosen by Hermes
category: other
credentials:
  - name: api_token
    env_vars: [SPARK_LITELLM_API_KEY]
    required: true
    auth_style: bearer
    header_name: authorization
endpoints:
  - host: host.openshell.internal
    port: ${port}
    protocol: rest
    enforcement: enforce
    rules:
      - allow: {method: GET, path: /v1/models}
      - allow: {method: POST, path: /v1/chat/completions}
      - allow: {method: POST, path: /v1/responses}
binaries: ["/opt/hermes/.venv/bin/python*", "/opt/hermes/tools/python-*/bin/python3*"]
inference_capable: false
EOF
  openshell provider profile import --file "${dir}/profile.yaml" >/dev/null 2>&1 || rc=1
  rm -rf "$dir"
  return "$rc"
}

workspace_configure_hermes_models() {
  local base_url port key current settings=() action=(create --type "${WORKSPACE_HERMES_MODELS_PROVIDER}-v1" --name)
  base_url=$(workspace_hermes_inference_base_url)
  port=$(gateway_configured_port)
  # Another LiteLLM has its own address and key: Hermes keeps the one route.
  [[ "$base_url" == "http://host.openshell.internal:${port}/v1" ]] || return 0
  workspace_openshell_providers_v2_enabled ||
    openshell settings set --global --key providers_v2_enabled --value true --yes >/dev/null 2>&1 ||
    return 1
  workspace_hermes_models_profile "$port" && key=$(gateway_managed_client_key) || return 1
  ! workspace_hermes_models_stored || action=(update)
  SPARK_LITELLM_API_KEY="$key" openshell provider "${action[@]}" "$WORKSPACE_HERMES_MODELS_PROVIDER" \
    --credential SPARK_LITELLM_API_KEY >/dev/null 2>&1 || return 1
  workspace_hermes_models_attached ||
    openshell sandbox provider attach "$WORKSPACE_HERMES_SANDBOX" "$WORKSPACE_HERMES_MODELS_PROVIDER" >/dev/null 2>&1 ||
    return 1
  if ! workspace_hermes_gateway_has_env SPARK_LITELLM_API_KEY; then
    warn "Restarting Hermes so that it can choose models"
    workspace_restart_hermes_sandbox && workspace_hermes_gateway_has_env SPARK_LITELLM_API_KEY || return 1
  fi
  # Without an entry of its own, inference.local would show every model of LiteLLM
  # and answer them all with the selected one.
  current=$(workspace_hermes_config_json) || return 1
  jq -e '.providers["spark-main"]' <<< "$current" >/dev/null 2>&1 ||
    settings+=(providers.spark-main "$(jq -nc --arg model "$(jq -r '.model.default // "main"' <<< "$current")" '{
      name: "Spark main", api: "https://inference.local/v1", api_key: "openshell",
      discover_models: false, models: [$model]}')")
  # A list that already uses this key is a choice of the user.
  jq -e '[.providers[]? | objects | select(.key_env == "SPARK_LITELLM_API_KEY")] | length > 0' \
    <<< "$current" >/dev/null 2>&1 ||
    settings+=(providers.spark "$(jq -nc --arg api "$base_url" \
      '{name: "Spark", api: $api, key_env: "SPARK_LITELLM_API_KEY"}')")
  [[ "${#settings[@]}" -gt 0 ]] || return 0
  workspace_hermes_config_set "${settings[@]}" &&
    workspace_hermes_restart_gateway &&
    info "Hermes can choose any model of LiteLLM"
}

# The selected model still works without this, so it never stops a setup.
workspace_offer_hermes_models() {
  workspace_configure_hermes_models ||
    warn "Hermes can only use its selected model; to try again: spark ws repair"
}

# The IANA time zone of this machine, such as Europe/Madrid. The link also covers
# macOS. Anything that does not look like a zone ("n/a", a path) is skipped.
workspace_host_timezone() {
  local etc="${1:-/etc}" zone link
  link=$(readlink "${etc}/localtime" 2>/dev/null || true)
  for zone in \
    "$(timedatectl show -p Timezone --value 2>/dev/null || true)" \
    "$(head -n 1 "${etc}/timezone" 2>/dev/null || true)" \
    "${link##*/zoneinfo/}"; do
    [[ "$zone" =~ ^[A-Z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+)*$ ]] || continue
    printf '%s\n' "$zone"
    return 0
  done
  return 1
}

# The sandbox runs in UTC, so scheduled tasks would run at another hour. A zone
# that Hermes already has is a choice of the user, and Spark keeps it.
workspace_configure_hermes_timezone() {
  local current zone
  current=$(workspace_hermes_config_json) || return 1
  ! jq -e '(.timezone // "") != ""' <<< "$current" >/dev/null 2>&1 || return 0
  zone=$(workspace_host_timezone) ||
    { warn "Time zone of this machine not found; Hermes keeps its own"; return 0; }
  workspace_hermes_config_set timezone "$(workspace_hermes_json_string "$zone")" &&
    info "Hermes uses the time zone of this machine: ${zone}"
}

workspace_configure_hermes_cli_toolsets() {
  local current toolsets
  current=$(workspace_hermes_config_json) || return 1
  toolsets=$(printf '%s\n' "$current" | jq -c \
    --arg enabled "$WORKSPACE_HERMES_CLI_TOOLSETS_DEFAULT" \
    --arg disabled "$WORKSPACE_HERMES_CLI_TOOLSETS_DISABLED" '
      ($disabled | split(" ")) as $off
      | ((.platform_toolsets.cli // []) + ($enabled | split(" ")) | unique)
      | map(. as $tool | select(($off | index($tool)) == null))
    ' 2>/dev/null) || return 1
  workspace_hermes_config_set platform_toolsets.cli "$toolsets"
}

workspace_hermes_cli_toolsets_ready() {
  local out tool
  out=$(workspace_hermes_exec --timeout 30 -- env NO_COLOR=1 hermes tools list --platform cli 2>/dev/null) || return 1
  for tool in $WORKSPACE_HERMES_CLI_TOOLSETS_DEFAULT; do
    grep -Eq "enabled[[:space:]]+${tool}([[:space:]]|$)" <<< "$out" || return 1
  done
  for tool in $WORKSPACE_HERMES_CLI_TOOLSETS_DISABLED; do
    ! grep -Eq "enabled[[:space:]]+${tool}([[:space:]]|$)" <<< "$out" || return 1
  done
}

# --- Web search --------------------------------------------------------------

# Hermes comes without a web search. Any other than the one that Spark sets is a
# choice of the user, and Spark keeps it.
workspace_hermes_web_chosen_by_user() {
  jq -e '[.web.backend, .web.search_backend] | any((. // "ddgs") | . != "" and . != "ddgs")' \
    <<< "$1" >/dev/null 2>&1
}

workspace_hermes_ddg_search_ready() {
  workspace_hermes_exec --timeout 30 -- /opt/hermes/.venv/bin/python -c '
from ddgs import DDGS
results = DDGS(timeout=10).text("Spark web search readiness", max_results=1, backend="duckduckgo")
raise SystemExit(0 if results else 1)
' >/dev/null 2>&1
}

workspace_hermes_web_ready() {
  local current
  workspace_hermes_sandbox_policy_ready || return 1
  current=$(workspace_hermes_config_json 2>/dev/null) || return 1
  workspace_hermes_cli_toolsets_ready || return 1
  # No real search here: it could use a paid quota.
  workspace_hermes_web_chosen_by_user "$current" && return 0
  printf '%s\n' "$current" | jq -e '
    .web.backend == "ddgs" and .web.search_backend == "ddgs" and
    ((.plugins.enabled // []) | index("web-spark-ddgs")) != null' >/dev/null 2>&1 || return 1
  workspace_hermes_ddg_search_ready
}

workspace_hermes_tavily_key_stored() {
  openshell provider list 2>/dev/null | grep -Eq "^${WORKSPACE_HERMES_TAVILY_PROVIDER}[[:space:]]"
}

# OpenShell keeps the key outside Hermes, so a recreated Hermes can use it too.
workspace_configure_hermes_tavily() {
  openshell sandbox provider list "$WORKSPACE_HERMES_SANDBOX" 2>/dev/null |
    grep -Eq "^${WORKSPACE_HERMES_TAVILY_PROVIDER}[[:space:]]" ||
    openshell sandbox provider attach "$WORKSPACE_HERMES_SANDBOX" "$WORKSPACE_HERMES_TAVILY_PROVIDER" >/dev/null 2>&1 ||
    return 1
  if ! workspace_hermes_gateway_has_env TAVILY_API_KEY; then
    warn "Restarting Hermes so that it gets TAVILY_API_KEY"
    workspace_restart_hermes_sandbox && workspace_hermes_gateway_has_env TAVILY_API_KEY || return 1
  fi
  # Last, because Spark does not change a web search that is already chosen.
  workspace_configure_hermes_cli_toolsets &&
    workspace_hermes_config_set web.backend '"tavily"' web.search_backend '"tavily"' &&
    workspace_hermes_restart_gateway &&
    info "Hermes searches the web with Tavily"
}

workspace_configure_hermes_web() {
  local current enabled disabled
  workspace_reconcile_hermes_sandbox_policy || return 1
  current=$(workspace_hermes_config_json) || return 1
  if workspace_hermes_web_chosen_by_user "$current"; then
    workspace_configure_hermes_cli_toolsets
    return
  fi
  if workspace_hermes_tavily_key_stored; then
    workspace_configure_hermes_tavily
    return
  fi
  enabled=$(printf '%s\n' "$current" | jq -c '((.plugins.enabled // []) + ["web-spark-ddgs"]) | unique') || return 1
  disabled=$(printf '%s\n' "$current" | jq -c '((.plugins.disabled // []) + ["web/ddgs"]) | unique') || return 1
  workspace_hermes_config_set \
    plugins.enabled "$enabled" \
    plugins.disabled "$disabled" \
    web.backend '"ddgs"' \
    web.search_backend '"ddgs"' &&
    workspace_configure_hermes_cli_toolsets &&
    workspace_hermes_restart_gateway &&
    workspace_hermes_ddg_search_ready
}

workspace_hermes_session_delete_ready() {
  workspace_hermes_exec --timeout 20 -- /opt/hermes/.venv/bin/python -c '
import sqlite3
import time
import uuid

probe = "spark-doctor-delete-probe-" + uuid.uuid4().hex
conn = sqlite3.connect("/sandbox/.hermes/state.db", isolation_level=None, timeout=5)
conn.execute("PRAGMA foreign_keys=ON")
try:
    conn.execute("BEGIN IMMEDIATE")
    conn.execute(
        "INSERT INTO sessions(id, source, started_at) VALUES (?, ?, ?)",
        (probe, "spark-doctor", time.time()),
    )
    conn.execute("DELETE FROM sessions WHERE id = ?", (probe,))
finally:
    conn.rollback()
    conn.close()
' >/dev/null 2>&1
}

# --- Sign-in -----------------------------------------------------------------

# Hermes asks for the user and password itself. Spark keeps only the hash.
workspace_hermes_login_value() {
  [[ -f "$WORKSPACE_HERMES_LOGIN_FILE" ]] || return 1
  sed -n "s/^${1}=//p" "$WORKSPACE_HERMES_LOGIN_FILE" | head -n 1
}

workspace_hermes_login_ready() {
  local key
  for key in user password_hash secret; do
    [[ -n "$(workspace_hermes_login_value "$key" 2>/dev/null)" ]] || return 1
  done
}

# Arguments: user and password. The password goes to the hash through its input,
# never as an argument.
workspace_hermes_store_login() {
  local user="$1" password="$2" tag hash secret
  [[ "$user" =~ ^[A-Za-z0-9_.@-]+$ ]] || { err "The Hermes user name is not valid: ${user}"; return 1; }
  [[ "${#password}" -ge 8 ]] || { err "The Hermes password needs at least 8 characters"; return 1; }
  workspace_hermes_build_image || return 1
  tag=$(workspace_hermes_image_tag) || return 1
  hash=$(printf '%s' "$password" | docker run --rm -i --network none --entrypoint /opt/hermes/.venv/bin/python \
    "$tag" -c 'import sys; sys.path.insert(0, "/opt/hermes")
from plugins.dashboard_auth.basic import hash_password
print(hash_password(sys.stdin.read()))' | tail -n 1) || return 1
  [[ -n "$hash" && "$hash" != *[[:space:]]* ]] || { err "Could not protect the Hermes password"; return 1; }
  secret=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
  mkdir -p "$WORKSPACE_CONFIG_DIR"
  (umask 077; printf 'user=%s\npassword_hash=%s\nsecret=%s\n' "$user" "$hash" "$secret" > "$WORKSPACE_HERMES_LOGIN_FILE") &&
    chmod 600 "$WORKSPACE_HERMES_LOGIN_FILE" &&
    info "Hermes sign-in saved for user ${user}"
}

# Store the sign-in from --hermes-password-file, or ask for it in a terminal.
workspace_hermes_prepare_login() {
  local file="${SPARK_WORKSPACE_HERMES_PASSWORD_FILE:-}" user password="" again=""
  user="${SPARK_WORKSPACE_HERMES_USER:-$(workspace_hermes_login_value user 2>/dev/null || true)}"
  [[ -n "$user" ]] || user=hermes
  if [[ -n "$file" ]]; then
    [[ -f "$file" ]] || { err "Password file not found: ${file}"; return 1; }
    IFS= read -r password < "$file" || [[ -n "$password" ]] || return 1
    workspace_hermes_store_login "$user" "$password"
    return
  fi
  workspace_hermes_login_ready && return 0
  is_interactive || return 1
  printf "  Password for the Hermes user %s (8 characters or more): " "$user" >&2
  read -rs password || return 1
  printf "\n  Again: " >&2
  read -rs again || return 1
  printf "\n" >&2
  [[ "$password" == "$again" ]] || { err "The passwords are not the same"; return 1; }
  workspace_hermes_store_login "$user" "$password"
}

# Without a sign-in Hermes gets no public address, so it only answers locally.
workspace_configure_hermes_login() {
  local url
  if ! workspace_hermes_login_ready; then
    workspace_hermes_config_set dashboard.public_url null dashboard.basic_auth null
    return
  fi
  url=$(workspace_read_env HERMES_URL 2>/dev/null || true)
  [[ -n "$url" ]] || return 1
  workspace_hermes_config_set \
    dashboard.public_url "$(workspace_hermes_json_string "$url")" \
    dashboard.basic_auth.username "$(workspace_hermes_json_string "$(workspace_hermes_login_value user)")" \
    dashboard.basic_auth.password_hash "$(workspace_hermes_json_string "$(workspace_hermes_login_value password_hash)")" \
    dashboard.basic_auth.secret "$(workspace_hermes_json_string "$(workspace_hermes_login_value secret)")"
}

workspace_hermes_auth_required() {
  curl -fsS --max-time 3 "http://$(workspace_hermes_bind_host):${WORKSPACE_HERMES_PORT}/api/status" 2>/dev/null |
    jq -e '.auth_required == true' >/dev/null 2>&1
}

workspace_hermes_login_enforced() {
  ! workspace_hermes_login_ready || workspace_hermes_auth_required
}

# Hermes may be running without the sign-in that was just saved. Turn it on
# before Tailscale publishes Hermes.
workspace_hermes_enforce_login() {
  ! workspace_hermes_legacy && workspace_hermes_dashboard_local_ready || return 0
  ! workspace_hermes_auth_required || return 0
  workspace_configure_hermes_login && workspace_hermes_restart_dashboard && workspace_hermes_auth_required ||
    die "Could not turn on the Hermes sign-in, so it was not published" "Run: spark ws repair"
}

# --- Processes and ports -----------------------------------------------------

# The main process of the sandbox starts a process again when it ends. Wait for
# the new one: the old one can still answer for a moment.
workspace_hermes_restart_process() {
  local container
  container=$(workspace_hermes_running_container_name) || return 1
  docker exec "$container" sh -c '
    file="/tmp/spark-$1.pid"
    old=$(cat "$file") || exit 1
    kill "$old" 2>/dev/null
    tries=0
    while [ "$(cat "$file")" = "$old" ] && [ "$tries" -lt 60 ]; do
      sleep 1
      tries=$((tries + 1))
    done
    [ "$(cat "$file")" != "$old" ]
  ' spark-restart "$1" >/dev/null 2>&1 || return 1
  workspace_hermes_wait_ready
}

workspace_hermes_restart_gateway() {
  workspace_hermes_restart_process gateway
}

workspace_hermes_restart_dashboard() {
  workspace_hermes_restart_process dashboard
}

workspace_hermes_gateway_has_env() {
  local container
  container=$(workspace_hermes_running_container_name) || return 1
  docker exec "$container" sh -c '
    tr "\0" "\n" < "/proc/$(cat /tmp/spark-gateway.pid)/environ" | grep -q "^$1="
  ' spark-env "$1" >/dev/null 2>&1
}

# Ports mode publishes Hermes on the Tailscale address, else only on this machine.
workspace_hermes_bind_host() {
  local addr
  if [[ "$(workspace_read_env WORKSPACE_TAILSCALE_MODE 2>/dev/null || true)" == "ports" ]] &&
    workspace_hermes_login_ready; then
    addr=$(workspace_read_env WORKSPACE_TAILSCALE_BIND_ADDR 2>/dev/null || true)
    if workspace_tailscale_bind_addr_ok "$addr"; then
      printf '%s\n' "$addr"
      return 0
    fi
  fi
  printf '127.0.0.1\n'
}

workspace_hermes_keeps_legacy() {
  [[ "${SPARK_WORKSPACE_HERMES_MIGRATE:-0}" != "1" ]] && workspace_hermes_legacy
}

# Port that "tailscale serve" points to. NemoHermes installs need the proxy.
workspace_hermes_serve_port() {
  if workspace_hermes_keeps_legacy; then
    printf '%s\n' "$WORKSPACE_HERMES_TAILSCALE_PROXY_PORT"
  else
    printf '%s\n' "$WORKSPACE_HERMES_PORT"
  fi
}

workspace_hermes_publishable() {
  workspace_hermes_keeps_legacy || workspace_hermes_login_ready
}

workspace_hermes_dashboard_local_ready() {
  workspace_http_ready "http://$(workspace_hermes_bind_host):${WORKSPACE_HERMES_PORT}/api/status"
}

workspace_hermes_local_api_ready() {
  workspace_hermes_api_ready_at "http://127.0.0.1:${WORKSPACE_HERMES_LOCAL_PORT}"
}

workspace_hermes_systemd() {
  [[ "$SPARK_OS" == "Linux" ]] && command -v systemctl >/dev/null 2>&1 &&
    systemctl --user show-environment >/dev/null 2>&1
}

workspace_hermes_forward_unit() {
  printf 'spark-hermes-forward-%s.service\n' "$1"
}

# A user service keeps each port open, also after a reboot.
workspace_hermes_start_forward() {
  local port="$1" bind="$2" unit dir bin
  if workspace_hermes_systemd; then
    bin=$(command -v openshell) || return 1
    unit=$(workspace_hermes_forward_unit "$port")
    dir="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user"
    mkdir -p "$dir" || return 1
    cat > "${dir}/${unit}" <<EOF
[Unit]
Description=Spark: Hermes port ${port}
After=default.target

[Service]
ExecStart=${bin} forward start ${bind}:${port} ${WORKSPACE_HERMES_SANDBOX}
Restart=always
RestartSec=10

[Install]
WantedBy=default.target
EOF
    systemctl --user daemon-reload >/dev/null 2>&1 &&
      systemctl --user enable "$unit" >/dev/null 2>&1 &&
      systemctl --user restart "$unit" >/dev/null 2>&1
  else
    openshell forward stop "$port" "$WORKSPACE_HERMES_SANDBOX" >/dev/null 2>&1 || true
    openshell forward start --background "${bind}:${port}" "$WORKSPACE_HERMES_SANDBOX" >/dev/null 2>&1
  fi
}

workspace_hermes_start_forwards() {
  workspace_hermes_start_forward "$WORKSPACE_HERMES_PORT" "$(workspace_hermes_bind_host)" &&
    workspace_hermes_start_forward "$WORKSPACE_HERMES_LOCAL_PORT" 127.0.0.1
}

workspace_hermes_stop_forwards() {
  local port
  for port in "$WORKSPACE_HERMES_PORT" "$WORKSPACE_HERMES_LOCAL_PORT"; do
    if workspace_hermes_systemd; then
      systemctl --user disable --now "$(workspace_hermes_forward_unit "$port")" >/dev/null 2>&1 || true
    fi
    openshell forward stop "$port" "$WORKSPACE_HERMES_SANDBOX" >/dev/null 2>&1 || true
  done
}

workspace_hermes_forwards_ready() {
  if workspace_hermes_legacy; then
    workspace_hermes_local_api_ready
    return
  fi
  workspace_hermes_dashboard_local_ready && workspace_hermes_local_api_ready
}

workspace_hermes_wait_phase() {
  local name="$1" phase="$2" attempt attempts="${SPARK_WORKSPACE_HERMES_START_ATTEMPTS:-60}"
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    [[ "$(workspace_hermes_phase "$name")" == "$phase" ]] && return 0
    sleep 1
  done
  return 1
}

workspace_hermes_wait_ready() {
  local attempt attempts="${SPARK_WORKSPACE_HERMES_START_ATTEMPTS:-60}"
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    workspace_hermes_dashboard_local_ready && workspace_hermes_local_api_ready && return 0
    sleep 1
  done
  return 1
}

# Start the sandbox and its ports. Keeps the old name: callers only want Hermes up.
workspace_start_hermes_private_proxy() {
  local phase
  workspace_refresh_openshell_client_cert || warn "Could not renew the OpenShell client certificate"
  if workspace_hermes_legacy; then
    workspace_legacy_hermes_start
    return
  fi
  phase=$(workspace_hermes_phase)
  case "$phase" in
    Ready) ;;
    Stopped) openshell sandbox start "$WORKSPACE_HERMES_SANDBOX" >/dev/null 2>&1 || return 1 ;;
    Error)
      err "The Hermes sandbox ended and OpenShell cannot start it again; run: spark ws repair"
      return 1
      ;;
    "") return 1 ;;
  esac
  workspace_hermes_wait_phase "$WORKSPACE_HERMES_SANDBOX" Ready || return 1
  if ! workspace_hermes_dashboard_local_ready || ! workspace_hermes_local_api_ready; then
    workspace_hermes_start_forwards || return 1
  fi
  workspace_hermes_wait_ready
}

workspace_pause_hermes_private_proxy() {
  if workspace_hermes_legacy; then
    workspace_legacy_hermes_stop
    return
  fi
  workspace_hermes_stop_forwards
  openshell sandbox stop "$WORKSPACE_HERMES_SANDBOX" >/dev/null 2>&1
}

# The processes get the variables of new providers only from a new start.
workspace_restart_hermes_sandbox() {
  workspace_pause_hermes_private_proxy && workspace_start_hermes_private_proxy
}

workspace_hermes_running() {
  if workspace_hermes_legacy; then
    workspace_hermes_running_container_name "$WORKSPACE_HERMES_LEGACY_SANDBOX" >/dev/null
    return
  fi
  [[ "$(workspace_hermes_phase)" == "Ready" ]]
}

workspace_hermes_dashboard_url_ready() {
  local url
  url=$(workspace_read_env HERMES_URL 2>/dev/null || true)
  workspace_hermes_login_ready || { workspace_hermes_dashboard_local_ready; return; }
  [[ -n "$url" ]] && workspace_http_ready "${url%/}/api/status"
}

# --- Skills ------------------------------------------------------------------

workspace_install_hermes_skill() {
  local dir="$1" name="${1##*/}" target
  target="/sandbox/.hermes/skills/${name}"
  workspace_hermes_exec --timeout 20 -- cat "${target}/SKILL.md" 2>/dev/null |
    cmp -s - "${dir}/SKILL.md" && return 0
  workspace_hermes_exec --timeout 30 --stdin -- sh -c 'mkdir -p "$1" && cat > "$1/SKILL.md"' \
    spark-skill "$target" < "${dir}/SKILL.md" >/dev/null 2>&1
}

workspace_remove_hermes_skill() {
  # An empty name would reach every skill.
  [[ "${1:-}" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
  workspace_hermes_exec --timeout 20 -- rm -rf "/sandbox/.hermes/skills/$1" >/dev/null 2>&1
}

# --- Status ------------------------------------------------------------------

workspace_print_verbose_hermes_status() {
  local sandbox
  sandbox=$(workspace_hermes_active_sandbox)
  printf "  ${BOLD}Hermes details${NC}\n"
  if workspace_hermes_legacy; then
    printf "  NemoHermes install. To replace it: %s\n" "$(workspace_hermes_legacy_hint)"
  else
    printf "  Image: %s\n" "$(workspace_hermes_sandbox_image 2>/dev/null || printf 'none')"
    printf "  Sign-in: %s\n" "$(workspace_hermes_login_value user 2>/dev/null || printf 'not set')"
  fi
  openshell sandbox get "$sandbox" 2>/dev/null || warn "Hermes sandbox not found"
}

workspace_hermes_logs() {
  local container
  if workspace_hermes_legacy; then
    nemohermes hermes logs 2>/dev/null || nemohermes logs 2>/dev/null
    return
  fi
  container=$(workspace_hermes_container_name) || return 1
  if ! workspace_hermes_running_container_name >/dev/null; then
    openshell logs "$WORKSPACE_HERMES_SANDBOX" 2>/dev/null
    return
  fi
  docker exec "$container" tail -n 100 \
    /sandbox/.hermes/logs/spark-gateway.log /sandbox/.hermes/logs/spark-dashboard.log
}

# Hermes writes its own consistent archive of settings, chats and skills. The
# copy inside the sandbox is in /tmp, and the next backup writes over it.
workspace_hermes_backup() {
  local dir="$1" container remote="/tmp/spark-backup.zip"
  if workspace_hermes_legacy; then
    command -v nemohermes >/dev/null 2>&1 || return 1
    nemohermes hermes snapshot create >/dev/null 2>&1 && nemohermes backup-all >/dev/null 2>&1 || return 1
    printf 'ok\n' > "$dir/nemoclaw-backup.status"
    return 0
  fi
  workspace_hermes_running || { err "Hermes is stopped; start it with: spark ws start"; return 1; }
  container=$(workspace_hermes_container_name) || return 1
  workspace_hermes_exec --timeout 600 -- hermes backup --output "$remote" >/dev/null 2>&1 &&
    docker cp "${container}:${remote}" "$dir/hermes.zip" >/dev/null 2>&1
}

# Everything Spark decides about Hermes, in one place.
workspace_hermes_apply_settings() {
  local model="$1"
  workspace_hermes_ensure_inference_provider &&
    workspace_hermes_set_inference_route "$model" &&
    workspace_configure_hermes_model "$model" &&
    workspace_configure_hermes_runtime &&
    workspace_configure_hermes_timezone &&
    workspace_configure_hermes_login &&
    workspace_hermes_restart_dashboard &&
    workspace_hermes_restart_gateway
}

# --- Create, recreate and migrate --------------------------------------------

workspace_hermes_log_file() {
  mkdir -p "$WORKSPACE_CONFIG_DIR"
  printf '%s\n' "${WORKSPACE_CONFIG_DIR}/hermes-sandbox.log"
}

# Creating streams the output of the main process, which never ends, so it runs
# in the background until the sandbox is ready. With "hold", Hermes does not
# start before workspace_hermes_release.
workspace_hermes_create_sandbox() {
  local image="$1" hold="${2:-}" policy log pid attempt attempts="${SPARK_WORKSPACE_HERMES_CREATE_ATTEMPTS:-600}" rc=1
  local args=()
  policy=$(mktemp "${TMPDIR:-/tmp}/spark-hermes-policy.XXXXXX") || return 1
  workspace_hermes_base_policy > "$policy" || { rm -f "$policy"; return 1; }
  log=$(workspace_hermes_log_file)
  (umask 077; : >> "$log")
  args=(sandbox create --name "$WORKSPACE_HERMES_SANDBOX" --from "$image" --policy "$policy" --no-tty)
  ! workspace_hermes_tavily_key_stored || args+=(--provider "$WORKSPACE_HERMES_TAVILY_PROVIDER")
  ! workspace_hermes_models_stored || args+=(--provider "$WORKSPACE_HERMES_MODELS_PROVIDER")
  nohup openshell "${args[@]}" -- /usr/local/bin/spark-hermes-start \
    "$WORKSPACE_HERMES_PORT" "$WORKSPACE_HERMES_LOCAL_PORT" "$hold" >>"$log" 2>&1 </dev/null &
  pid=$!
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    case "$(workspace_hermes_phase)" in
      Ready) rc=0; break ;;
      Error) break ;;
    esac
    kill -0 "$pid" 2>/dev/null || [[ -n "$(workspace_hermes_phase)" ]] || break
    sleep 1
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -f "$policy"
  [[ "$rc" -eq 0 ]] || err "Could not create the Hermes sandbox (log: ${log})"
  return "$rc"
}

workspace_hermes_delete_sandbox() {
  local attempt
  openshell sandbox delete "$WORKSPACE_HERMES_SANDBOX" >/dev/null 2>&1 || return 1
  for ((attempt = 1; attempt <= 60; attempt++)); do
    workspace_hermes_container_name >/dev/null || return 0
    sleep 1
  done
  return 1
}

# Copy /sandbox/.hermes out of a container. It also works when it is stopped.
workspace_hermes_export_home() {
  local container="$1" dir="$2"
  (umask 077; mkdir -p "$dir") && docker cp "${container}:/sandbox/.hermes/." "$dir/" >/dev/null 2>&1
}

# Copy files into a held sandbox, as its user. Hermes is not running yet, so no
# open database gets in the way.
workspace_hermes_import_home() {
  local dir="$1" container
  container=$(workspace_hermes_container_name) || return 1
  COPYFILE_DISABLE=1 tar -C "$dir" --exclude '*.lock' --exclude '*.pid' --exclude '*.sock' -cf - . |
    docker exec -i -u 1500:1500 "$container" tar -C /sandbox/.hermes --no-same-owner -xf - >/dev/null 2>&1
}

workspace_hermes_release() {
  local container
  container=$(workspace_hermes_container_name) || return 1
  docker exec -u 1500:1500 "$container" touch /sandbox/.spark-released >/dev/null 2>&1
}

workspace_hermes_session_count() {
  python3 -I -c '
import pathlib, sqlite3, sys
home = pathlib.Path(sys.argv[1])
for name in ("runtime/state.db", "state.db"):
    path = home / name
    if path.is_file() and not path.is_symlink():
        print(sqlite3.connect(path).execute("select count(*) from sessions").fetchone()[0])
        break
else:
    print(0)
' "$1" 2>/dev/null
}

# Create the sandbox from an image and fill it with the files of a directory.
workspace_hermes_create_with_home() {
  local image="$1" dir="$2"
  workspace_hermes_create_sandbox "$image" hold &&
    workspace_hermes_import_home "$dir" &&
    workspace_hermes_release &&
    workspace_start_hermes_private_proxy
}

# A new sandbox with the current image and the same data. If it fails, the
# previous image gets the data back.
workspace_hermes_recreate() {
  local image old_image container saved
  workspace_refresh_openshell_client_cert || warn "Could not renew the OpenShell client certificate"
  workspace_hermes_build_image || return 1
  image=$(workspace_hermes_image_tag) || return 1
  container=$(workspace_hermes_container_name) || return 1
  old_image=$(workspace_hermes_sandbox_image) || return 1
  workspace_hermes_stop_forwards
  openshell sandbox stop "$WORKSPACE_HERMES_SANDBOX" >/dev/null 2>&1 || true
  docker stop "$container" >/dev/null 2>&1 || true
  saved="${WORKSPACE_DATA_DIR}/backups/hermes-home-$(date +%Y%m%d-%H%M%S)"
  workspace_hermes_export_home "$container" "$saved" ||
    { err "Could not copy the Hermes data; nothing was changed"; workspace_start_hermes_private_proxy || true; return 1; }
  info "Hermes data saved in ${saved}"
  workspace_hermes_delete_sandbox || { err "Could not remove the old Hermes sandbox"; return 1; }
  if workspace_hermes_create_with_home "$image" "$saved"; then
    workspace_hermes_reapply || warn "Some Hermes settings were not applied; run: spark ws repair"
    return 0
  fi
  err "The new Hermes does not work; going back to the previous one"
  ! workspace_hermes_container_name >/dev/null || workspace_hermes_delete_sandbox || return 1
  workspace_hermes_create_with_home "$old_image" "$saved" ||
    err "Could not restore the previous Hermes; its data is in ${saved}"
  return 1
}

# What a NemoHermes home has that Hermes can use. Its settings are written anew.
workspace_hermes_legacy_items() {
  local dir="$1" item
  for item in SOUL.md .hermes_history memories sessions skills cron plans workspace profiles cache \
    pairing platforms weixin skins plugins kanban.db; do
    [[ -e "${dir}/${item}" ]] && printf '%s\n' "$item"
  done
}

# From a copy of a NemoHermes home, keep what Hermes can use, in its new places.
workspace_hermes_stage_legacy() {
  local saved="$1" stage="$2" item
  local items=()
  (umask 077; mkdir -p "$stage") || return 1
  while IFS= read -r item; do items+=("$item"); done < <(workspace_hermes_legacy_items "$saved")
  if [[ "${#items[@]}" -gt 0 ]]; then
    (cd "$saved" && tar -cf - "${items[@]}") | tar -C "$stage" -xf - || return 1
  fi
  [[ ! -e "${stage}/plugins/nemoclaw" ]] || mv "${stage}/plugins/nemoclaw" "${saved}.plugin-nemoclaw"
  [[ ! -e "${stage}/plugins/web-spark-ddgs" ]] || mv "${stage}/plugins/web-spark-ddgs" "${saved}.plugin-ddgs"
  # NemoHermes keeps the databases in runtime/.
  if [[ -f "${saved}/runtime/state.db" ]]; then
    cp -p "${saved}/runtime/state.db"* "$stage/" || return 1
  fi
  if [[ -f "${saved}/runtime/cron-executions.db" && ! -f "${stage}/cron/executions.db" ]]; then
    mkdir -p "${stage}/cron" && cp -p "${saved}/runtime/cron-executions.db" "${stage}/cron/executions.db" || return 1
  fi
  # Clients of the API keep their key.
  if [[ -f "${saved}/.env" ]] && grep -q '^API_SERVER_KEY=' "${saved}/.env"; then
    (umask 077; grep '^API_SERVER_KEY=' "${saved}/.env" > "${stage}/.env")
  fi
}

# Copy a NemoHermes Hermes into the new sandbox. The old one stays stopped.
workspace_hermes_migrate() {
  local container saved stage image before after
  workspace_hermes_build_image || return 1
  image=$(workspace_hermes_image_tag) || return 1
  container=$(workspace_hermes_container_name "$WORKSPACE_HERMES_LEGACY_SANDBOX") || return 1
  workspace_legacy_hermes_stop || { err "Could not stop the NemoHermes Hermes"; return 1; }
  docker stop "$container" >/dev/null 2>&1 || true
  saved="${WORKSPACE_DATA_DIR}/backups/nemohermes-home-$(date +%Y%m%d-%H%M%S)"
  stage="${saved}.stage"
  if ! workspace_hermes_export_home "$container" "$saved" || ! workspace_hermes_stage_legacy "$saved" "$stage"; then
    err "Could not copy the NemoHermes data"
    workspace_legacy_hermes_start || true
    return 1
  fi
  before=$(workspace_hermes_session_count "$saved")
  if workspace_hermes_create_with_home "$image" "$stage"; then
    after=$(workspace_hermes_exec --timeout 30 -- /opt/hermes/.venv/bin/python -c '
import sqlite3
print(sqlite3.connect("/sandbox/.hermes/state.db").execute("select count(*) from sessions").fetchone()[0])
' 2>/dev/null | tail -n 1)
    if [[ "$after" =~ ^[0-9]+$ && "$after" -ge "${before:-0}" ]]; then
      info "Hermes migrated: ${after} chats; the NemoHermes copy stays stopped"
      return 0
    fi
    err "Only ${after:-0} of ${before} chats arrived"
  fi
  workspace_hermes_stop_forwards
  ! workspace_hermes_container_name >/dev/null || workspace_hermes_delete_sandbox || true
  err "Migration failed; starting NemoHermes again"
  workspace_legacy_hermes_start || true
  return 1
}

# --- Doctor ------------------------------------------------------------------

workspace_doctor_hermes_checks() {
  local model="$1" task_manager="$2"
  workspace_doctor_check "Hermes sandbox running" workspace_hermes_running
  workspace_doctor_check "Hermes runs the release that Spark pins" workspace_hermes_image_current
  workspace_doctor_check "Hermes local API is reachable" workspace_hermes_local_api_ready
  workspace_doctor_check "Hermes has a user and password" workspace_hermes_login_ready
  workspace_doctor_check "Hermes refuses requests without sign-in" workspace_hermes_login_enforced
  workspace_doctor_check "Hermes inference route uses selected LiteLLM model" workspace_hermes_inference_route_ready
  workspace_doctor_check "Hermes config model matches selected LiteLLM route" workspace_hermes_config_model_ready
  workspace_doctor_check "Hermes model supports automatic tool calling" model_server_tool_calling_ready "$model"
  workspace_doctor_check "Hermes context fits the effective vLLM context" workspace_model_context_ready "$model"
  workspace_doctor_check "Hermes output and reasoning limits are configured" workspace_hermes_runtime_config_ready
  workspace_doctor_check "Hermes CLI uses the balanced local-model tool profile" workspace_hermes_cli_toolsets_ready
  workspace_doctor_check "Hermes web search is ready" workspace_hermes_web_ready
  workspace_doctor_check "Hermes session store supports deletion" workspace_hermes_session_delete_ready
  case "$task_manager" in
    super-productivity)
      workspace_doctor_check "Hermes reaches the Super Productivity API" workspace_hermes_super_productivity_api_ready ;;
    todoist) workspace_doctor_check "Hermes reaches the Todoist API" workspace_hermes_todoist_api_ready ;;
    *) workspace_doctor_check "Hermes reaches Vikunja as bot-hermes" workspace_hermes_vikunja_api_ready ;;
  esac
  workspace_doctor_check "Hermes dashboard URL is reachable" workspace_hermes_dashboard_url_ready
}

# --- Setup -------------------------------------------------------------------

workspace_hermes_reapply() {
  local model
  model=$(workspace_read_env HERMES_MODEL 2>/dev/null || printf 'main')
  workspace_hermes_apply_settings "$model" && workspace_configure_hermes_web || return 1
  workspace_offer_hermes_models
  case "$(workspace_task_manager)" in
    super-productivity) workspace_setup_hermes_super_productivity_access ;;
    todoist) workspace_setup_hermes_todoist_access ;;
    *) workspace_setup_hermes_vikunja_access ;;
  esac
}

# Only an explicit answer replaces NemoHermes: never "--yes" by itself.
workspace_hermes_decide_migration() {
  local auto_yes="$1"
  [[ "${SPARK_WORKSPACE_HERMES_MIGRATE:-0}" != "1" ]] || return 0
  [[ "$auto_yes" != "1" ]] && is_interactive || return 0
  if confirm "Replace NemoHermes with Hermes ${WORKSPACE_HERMES_RELEASE}? Chats and skills are copied; the old one stays stopped."; then
    SPARK_WORKSPACE_HERMES_MIGRATE=1
  fi
  return 0
}

# Before Tailscale: it only publishes Hermes when it has a password.
workspace_hermes_prepare_publishing() {
  workspace_hermes_legacy && workspace_hermes_decide_migration "$1"
  if workspace_hermes_keeps_legacy; then
    workspace_start_hermes_dashboard_proxy
    return
  fi
  if workspace_hermes_prepare_login; then
    workspace_hermes_enforce_login
    return 0
  fi
  # Without a password a migration would leave Hermes without its address.
  if workspace_hermes_legacy; then
    SPARK_WORKSPACE_HERMES_MIGRATE=0
    workspace_start_hermes_dashboard_proxy || return 1
    err "The migration needs a password: add --hermes-password-file FILE"
    return 1
  fi
  [[ -z "${SPARK_WORKSPACE_HERMES_PASSWORD_FILE:-}" ]] || return 1
  warn "Hermes has no password, so it will not be published"
}

workspace_setup_hermes() {
  local model="$1" tailnet="$2" check_only="$3" hermes_url litellm_model
  hermes_url=$(workspace_read_env HERMES_URL 2>/dev/null || true)
  [[ -n "$hermes_url" ]] || hermes_url=$(workspace_url_for hermes "$tailnet" "$WORKSPACE_HERMES_PORT")
  if [[ -z "$hermes_url" && "$check_only" != "1" ]]; then
    setup_fail "Hermes URL is not configured; fix Tailscale workspace access first"
    return 0
  fi
  if workspace_hermes_keeps_legacy; then
    warn "Hermes still runs on NemoHermes and was not changed; to replace it: $(workspace_hermes_legacy_hint)"
    return 0
  fi
  if [[ "$check_only" == "1" ]]; then
    if workspace_hermes_container_name >/dev/null; then
      info "Hermes sandbox present"
    else
      setup_fail "Hermes is not installed"
    fi
    return 0
  fi
  litellm_model=$(workspace_litellm_model_name "$model")
  workspace_ensure_openshell || { setup_fail "OpenShell is not working"; return 0; }
  workspace_start_hermes_gateway_proxy ||
    { setup_fail "Could not expose LiteLLM on the private OpenShell bridge"; return 0; }
  workspace_hermes_ensure_inference_provider && workspace_hermes_set_inference_route "$litellm_model" ||
    { setup_fail "Could not configure the Hermes model route"; return 0; }
  if workspace_hermes_legacy; then
    workspace_hermes_migrate ||
      { workspace_set_env_key HERMES_ONBOARD_STATUS manual
        setup_fail "Could not migrate Hermes; NemoHermes keeps running"
        # Tailscale already points to the new Hermes: point it back.
        SPARK_WORKSPACE_HERMES_MIGRATE=0
        workspace_configure_tailscale "$tailnet" 0 "" 1
        return 0; }
  elif ! workspace_hermes_container_name >/dev/null; then
    workspace_hermes_build_image &&
      workspace_hermes_create_sandbox "$(workspace_hermes_image_tag)" &&
      workspace_start_hermes_private_proxy ||
      { workspace_set_env_key HERMES_ONBOARD_STATUS manual
        setup_fail "Hermes onboarding failed: could not create the sandbox"; return 0; }
  else
    workspace_start_hermes_private_proxy || { setup_fail "Could not start Hermes"; return 0; }
  fi
  if ! workspace_hermes_apply_settings "$litellm_model" || ! workspace_configure_hermes_web; then
    workspace_set_env_key HERMES_ONBOARD_STATUS manual
    setup_fail "Hermes onboarding failed; run: spark ws repair"
  elif ! workspace_hermes_session_delete_ready; then
    workspace_set_env_key HERMES_ONBOARD_STATUS manual
    setup_fail "Hermes session store does not support deletion"
  else
    workspace_offer_hermes_models
    workspace_set_env_key HERMES_ONBOARD_STATUS configured
    info "Hermes ready with ${litellm_model}"
  fi
}

# The sandbox holds the chats, so uninstall stops it and keeps it.
workspace_hermes_uninstall() {
  local dry_run="$1"
  command -v openshell >/dev/null 2>&1 && workspace_hermes_container_name >/dev/null || return 0
  if [[ "$dry_run" == "1" ]]; then
    printf "  would stop the Hermes sandbox and remove its port services\n"
    return 0
  fi
  workspace_hermes_stop_forwards
  openshell sandbox stop "$WORKSPACE_HERMES_SANDBOX" >/dev/null 2>&1 || true
  info "Hermes sandbox stopped and kept; to delete it: openshell sandbox delete ${WORKSPACE_HERMES_SANDBOX}"
}

# --- NemoHermes installations ------------------------------------------------

workspace_legacy_hermes_start() {
  command -v nemohermes >/dev/null 2>&1 || return 1
  NEMOCLAW_SANDBOX_NAME=hermes nemohermes hermes start >/dev/null 2>&1 || true
  NEMOCLAW_SANDBOX_NAME=hermes nemohermes hermes recover >/dev/null 2>&1 || true
  workspace_start_hermes_dashboard_proxy || return 1
  local attempt attempts="${SPARK_WORKSPACE_HERMES_START_ATTEMPTS:-60}"
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    workspace_hermes_local_api_ready && return 0
    sleep 1
  done
  return 1
}

workspace_legacy_hermes_stop() {
  workspace_stop_hermes_dashboard_proxy
  if command -v nemohermes >/dev/null 2>&1; then
    NEMOCLAW_SANDBOX_NAME=hermes nemohermes hermes stop >/dev/null 2>&1 && return 0
  fi
  openshell sandbox stop "$WORKSPACE_HERMES_LEGACY_SANDBOX" >/dev/null 2>&1
}

workspace_hermes_legacy_hint() {
  printf '%s\n' "spark ws setup --migrate-hermes --hermes-password-file FILE"
}
