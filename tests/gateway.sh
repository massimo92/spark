#!/usr/bin/env bash
# Based on spark by Massimo Angelini - https://github.com/massimo92/spark
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export SPARK_BACKEND=vllm SPARK_ACCEL=cpu SPARK_GATEWAY_READY_ATTEMPTS=1
source "$ROOT/spark"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
passed=0
check() {
  local label="$1"; shift
  [[ -z "${SPARK_GATEWAY_TEST_FILTER:-}" || "$1" == "$SPARK_GATEWAY_TEST_FILTER" ]] || return 0
  local sandbox
  sandbox=$(mktemp -d "$TEST_ROOT/case.XXXXXX")
  local result=0
  set +e
  (set -e
    SPARK_CONFIG_DIR="$sandbox"; GATEWAY_CONFIG="$sandbox/gateway.json"; WORKSPACE_ENV_FILE="$sandbox/absent.env"
    # Routing/provider/access unit doubles. Native key HTTP/storage semantics are
    # covered independently by gateway-keys.sh and real gateway-integration.sh.
    gateway_auth_key() { printf 'sk-%064d\n' 1; }
    gateway_auth_ready() { return 0; }
    gateway_capabilities() { return 0; }
    gateway_database_prepare() { return 0; }
    gateway_database_migrate() { return 0; }
    gateway_virtual_ensure() { return 0; }
    gateway_virtual_create() { return 0; }
    gateway_virtual_validate() { [[ "$1" =~ ^sk-[a-f0-9]{64}$ ]]; }
    gateway_admin_post() { cat >/dev/null; printf '{}\n'; }
    "$@"
  )
  result=$?
  set -e
  if [[ "$result" == 0 ]]; then printf 'ok - %s\n' "$label"; passed=$((passed+1)); else printf 'not ok - %s\n' "$label"; exit 1; fi

}
private_mode() { [[ "$(bundle_path_mode "$1")" == "$2" ]]; }
database_ownership() {
  source "$ROOT/src/lib/78_gateway_keys.sh"
  local owner
  owner=$(gateway_database_owner)
  docker() {
    printf '%s\n' "$*" >> "$SPARK_CONFIG_DIR/database.calls"
    case "$1" in
      inspect) printf '%s\n' "$DATABASE_FIXTURE" ;;
      start|exec) return 0 ;;
      *) return 1 ;;
    esac
  }
  mkdir -p "$SPARK_CONFIG_DIR"
  DATABASE_FIXTURE=$(jq -nc --arg owner "$owner" '{Config:{Labels:{"io.spark.gateway-owner":$owner}},HostConfig:{NetworkMode:"bridge",PortBindings:{}},Mounts:[{Name:"spark-litellm-db-data",Destination:"/var/lib/postgresql/data"},{Name:"spark-litellm-db-socket",Destination:"/var/run/postgresql"}]}')
  ! gateway_database_prepare
  ! grep -q '^start ' "$SPARK_CONFIG_DIR/database.calls"
  DATABASE_FIXTURE=$(printf '%s' "$DATABASE_FIXTURE" | jq '.HostConfig.NetworkMode="none" | .Config.Labels["io.spark.gateway-owner"]="foreign"')
  ! gateway_database_prepare
  ! grep -q '^start ' "$SPARK_CONFIG_DIR/database.calls"
  DATABASE_FIXTURE=$(printf '%s' "$DATABASE_FIXTURE" | jq --arg owner "$owner" '.Config.Labels["io.spark.gateway-owner"]=$owner')
  gateway_database_prepare
  grep -q '^start spark-litellm-db' "$SPARK_CONFIG_DIR/database.calls"
}
database_uninstall_scope() {
  source "$ROOT/src/lib/78_gateway_keys.sh"
  mkdir -p "$SPARK_CONFIG_DIR"
  local owner
  owner=$(gateway_database_owner)
  docker() {
    printf '%s\n' "$*" >> "$SPARK_CONFIG_DIR/database.calls"
    case "$1" in
      inspect) [[ "${DATABASE_MISSING:-0}" != 1 ]] || return 1; printf '{"io.spark.gateway-owner":"%s"}\n' "$DATABASE_OWNER" ;;
      volume) [[ "$2" != inspect ]] || printf '{"io.spark.gateway-owner":"%s"}\n' "$DATABASE_OWNER" ;;
      rm) return 0 ;;
      *) return 1 ;;
    esac
  }
  DATABASE_OWNER=foreign
  ! gateway_database_remove 1
  ! grep -q '^rm ' "$SPARK_CONFIG_DIR/database.calls"
  DATABASE_OWNER="$owner"
  gateway_database_remove 0
  grep -q '^rm -f spark-litellm-db' "$SPARK_CONFIG_DIR/database.calls"
  ! grep -q '^volume rm ' "$SPARK_CONFIG_DIR/database.calls"
  DATABASE_MISSING=1
  gateway_database_remove 1
  grep -q '^volume rm spark-litellm-db-data' "$SPARK_CONFIG_DIR/database.calls"
  grep -q '^volume rm spark-litellm-db-socket' "$SPARK_CONFIG_DIR/database.calls"
}
token_persistence() {
  gateway_prepare_runtime vllm
  gateway_prepare_runtime vllm
  private_mode "$SPARK_CONFIG_DIR" 700 && private_mode "$(gateway_secrets_path)" 600
  ! grep -q LITELLM_MASTER_KEY "$(gateway_secrets_path)"
  ! gateway_env_set BAD $'injected\nTOKEN=value'
}
migrate() {
  gateway_save_config '{"enabled":true,"port":4321,"main":{"provider":"vllm","model":"Org/B"},"providers":{"openai":{"enabled":true,"api_key":"legacy-test-key","models":["test-model"]}}}'
  gateway_auth_ensure
  [[ "$(gateway_env_get OPENAI_API_KEY)" == legacy-test-key ]]
  jq -e '.port==4321 and .main.model=="Org/B" and (.providers.openai|has("api_key")|not)' "$GATEWAY_CONFIG" >/dev/null
  private_mode "$SPARK_CONFIG_DIR/gateway-migration" 700
  [[ -s "$SPARK_CONFIG_DIR/gateway-migration/gateway.json" ]]
}
served_name_routes() {
  gateway_prepare_runtime vllm
  gateway_set_main_model vllm Org/Renamed
  list_managed_containers() { printf 'renamed\tOrg/Renamed\t8000\nplain\tOrg/Plain\t8001\nunsafe\tOrg/Unsafe\t8002\n'; }
  docker() {
    [[ "$1" == inspect ]] || return 1
    case "${@: -1}" in
      renamed) printf '%s\n' '{"Entrypoint":["vllm","serve"],"Cmd":["Org/Renamed","--served-model-name","org/short","alias-two","--port","8000"]}' ;;
      plain) printf '%s\n' '{"Entrypoint":["vllm","serve"],"Cmd":["Org/Plain","--port","8001"]}' ;;
      unsafe) printf '%s\n' '{"Cmd":["Org/Unsafe","--served-model-name=bad\"name"]}' ;;
      *) return 1 ;;
    esac
  }
  local yaml
  yaml=$(gateway_generate_litellm_yaml)
  [[ "$yaml" == *'model_name: "vllm/Org/Renamed"'* && "$yaml" == *'model: "openai/org/short"'* ]]
  [[ "$yaml" != *'openai/Org/Renamed'* && "$yaml" != *'alias-two'* ]]
  [[ "$yaml" == *'model: "openai/Org/Plain"'* && "$yaml" == *'model: "openai/Org/Unsafe"'* ]]
  # Main reaches the same renamed backend.
  awk '/model_name: "main"/{getline; getline; print}' <<<"$yaml" | grep -q 'openai/org/short'
}
route_lifecycle() {
  gateway_prepare_runtime vllm
  gateway_set_main_model vllm Org/B
  list_managed_containers() { printf 'one\tOrg/A\t8000\nsecond\tOrg/B\t8001\n'; }
  local yaml
  yaml=$(gateway_generate_litellm_yaml)
  [[ "$yaml" == *'vllm/Org/A'* && "$yaml" == *'vllm/Org/B'* && "$yaml" == *'http://localhost:8001/v1'* && "$yaml" != *'vllm/*'* ]]
  list_managed_containers() { printf 'one\tOrg/A\t8000\n'; }
  yaml=$(gateway_generate_litellm_yaml)
  [[ "$yaml" != *'Org/B'* && "$yaml" != *'model_name: "main"'* ]]
  jq -e '.main.model=="Org/B"' "$GATEWAY_CONFIG" >/dev/null
  gateway_register_ollama alpha
  gateway_register_ollama beta
  gateway_forget_ollama alpha alpha
  jq -e '.providers.ollama.models==["beta"]' "$GATEWAY_CONFIG" >/dev/null
}
provider_modes() {
  gateway_prepare_runtime vllm
  gateway_capabilities() { return 0; }
  gateway_oauth_status() { printf credentials-present; }
  gateway_running_state() { return 1; }
  gateway_env_set XAI_API_KEY api-test-key
  gateway_add xai --auth oauth --model grok-test
  local yaml
  yaml=$(gateway_generate_litellm_yaml)
  [[ "$yaml" == *'"model":"xai/grok-test"'* && "$yaml" == *'"use_xai_oauth":true'* && "$yaml" != *'os.environ/XAI_API_KEY'* ]]
  gateway_add xai --auth api --model grok-second
  yaml=$(gateway_generate_litellm_yaml)
  [[ "$yaml" == *'os.environ/XAI_API_KEY'* && "$yaml" != *'use_xai_oauth'* && "$yaml" == *'grok-test'* ]]
  ! gateway_add claude_max --auth oauth --model anything
  gateway_capabilities() { return 1; }
  ! gateway_add chatgpt --model inaccessible
  jq -e '.providers.chatgpt==null' "$GATEWAY_CONFIG" >/dev/null
}
container_secrets() {
  gateway_prepare_runtime vllm
  gateway_capabilities() { return 0; }
  gateway_oauth_status() { printf credentials-present; }
  gateway_save_config '{"enabled":true,"port":4000,"providers":{"xai":{"enabled":true,"auth":"oauth","models":["grok-test"]}}}'
  docker() { printf '%s\n' "$*" >> "$SPARK_CONFIG_DIR/docker.calls"; }
  SPARK_OS=Linux
  gateway_start_container
  local calls key
  calls=$(cat "$SPARK_CONFIG_DIR/docker.calls"); key=$(gateway_auth_key)
  [[ "$calls" == *'--user '* && "$calls" == *'-e HOME=/tmp'* && "$calls" == *'--env-file'* && "$calls" == *'-e XAI_API_KEY='* && "$calls" == *'/tokens/xai'* && "$calls" == *'--host 127.0.0.1'* && "$calls" != *"$key"* ]]
}
sync_recovery() {
  gateway_prepare_runtime vllm
  printf 'previous routes\ngeneral_settings:\n  master_key: os.environ/LITELLM_MASTER_KEY\n' > "$SPARK_CONFIG_DIR/litellm_config.yaml"
  gateway_running_state() { return 0; }
  gateway_api_ready() { return 1; }
  docker() { [[ "$1" != inspect ]] || printf 'sha256:previous\n'; }
  gateway_start_container() { [[ -n "${GATEWAY_RESTORE_IMAGE:-}" ]]; }
  gateway_wait_ready() { return 0; }
  ! gateway_sync
  [[ "$(cat "$SPARK_CONFIG_DIR/litellm_config.yaml")" == $'previous routes\ngeneral_settings:\n  master_key: os.environ/LITELLM_MASTER_KEY' ]]
  [[ ! -d "$SPARK_CONFIG_DIR/gateway.lock" ]]
}
unchanged_sync() {
  gateway_prepare_runtime vllm
  gateway_generate_litellm_yaml > "$SPARK_CONFIG_DIR/litellm_config.yaml"
  gateway_running_state() { return 0; }
  gateway_api_ready() { return 0; }
  docker() { [[ "$1" != stop ]]; }
  gateway_wait_ready() { return 0; }
  gateway_sync_clients() { return 0; }
  gateway_start_container() { return 1; }
  gateway_sync
}
node_policy() {
  gateway_prepare_runtime vllm
  tailscale() {
    printf '%s\n' '{"Self":{"HostName":"gx10","DNSName":"gx10.example.ts.net.","TailscaleIPs":["100.64.0.1","fd7a:115c:a1e0::1"]},"Peer":{"a":{"HostName":"allowed","DNSName":"allowed.example.ts.net.","TailscaleIPs":["100.64.0.2","fd7a:115c:a1e0::2"]},"b":{"HostName":"denied","DNSName":"denied.example.ts.net.","TailscaleIPs":["100.64.0.3"]}}}'
  }
  gateway_access_allow allowed > /dev/null
  gateway_access_policy > "$SPARK_CONFIG_DIR/policy.json"
  jq -e '.grants[0].src==["100.64.0.2","fd7a:115c:a1e0::2"] and .grants[0].ip==["tcp:443"] and .grants[1].ip==["tcp:22"] and any(.tests[]; .src=="100.64.0.3" and has("deny"))' "$SPARK_CONFIG_DIR/policy.json" >/dev/null
  ! gateway_access_allow unknown
  jq -e '.access.policy_status=="pending"' "$GATEWAY_CONFIG" >/dev/null
}
serve_ownership() {
  gateway_prepare_runtime vllm
  # Tailnet ACLs can be administered externally, without a duplicate Spark allowlist.
  gateway_save_config '{"enabled":true,"port":4000,"providers":{"vllm":{"enabled":true}}}'
  gateway_wait_ready() { return 0; }
  gateway_access_https_ready() { return 0; }
  tailscale_funnel_status_active() { return 1; }
  list_managed_containers() { printf 'alpha\tOrg/A\t8000\n'; }
  tailscale() {
    case "$*" in
      'status --json') printf '{"Self":{"DNSName":"gx.example.ts.net."}}\n' ;;
      'serve status --json') cat "$SPARK_CONFIG_DIR/serve.json" ;;
      *) printf '%s\n' "$*" >> "$SPARK_CONFIG_DIR/serve.calls" ;;
    esac
  }
  printf '{"TCP":{"443":{"HTTPS":true}},"Web":{"gx.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://localhost:3456"}}}}}\n' > "$SPARK_CONFIG_DIR/serve.json"
  ! gateway_access_enable
  [[ ! -f "$SPARK_CONFIG_DIR/serve.calls" ]]
  cat > "$SPARK_CONFIG_DIR/serve.json" <<'JSON'
{"TCP":{"443":{"HTTPS":true},"8443":{"HTTPS":true},"9443":{"HTTPS":true}},"Web":{"gx.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://localhost:8000"}}},"gx.example.ts.net:8443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:4000"}}},"gx.example.ts.net:9443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:8000"}}},"gx.example.ts.net:5678":{"Handlers":{"/":{"Proxy":"http://localhost:5678"}}}},"Services":{"svc:n8n":{"TCP":{"443":{"HTTPS":true}}}}}
JSON
  gateway_access_enable
  local calls
  calls=$(cat "$SPARK_CONFIG_DIR/serve.calls")
  [[ "$calls" == *'--https=443 http://127.0.0.1:4000'* && "$calls" == *'--https=8443 off'* && "$calls" == *'--https=9443 off'* && "$calls" != *reset* && "$calls" != *'--https=22'* && "$calls" != *'--https=5678'* ]]
  jq -e '.access.port==443 and .access.ssh_port==22 and .access.enabled and .access.policy_status=="pending" and (.access.sources==null)' "$GATEWAY_CONFIG" >/dev/null
  ! gateway_access_enable --port 8443
  ! gateway_access_disable
  # The Spark metrics path may share the hostname; any other handler still blocks.
  local owned='{"TCP":{"443":{"HTTPS":true}},"Web":{"gx.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:4000"},"/spark":{"Proxy":"http://127.0.0.1:8791"}}}}}'
  printf '%s\n' "$owned" > "$SPARK_CONFIG_DIR/serve.json"; : > "$SPARK_CONFIG_DIR/serve.calls"
  gateway_access_enable >/dev/null
  [[ "$(cat "$SPARK_CONFIG_DIR/serve.calls")" != *'/spark'* ]]
  printf '%s\n' "${owned/8791/9999}" > "$SPARK_CONFIG_DIR/serve.json"
  ! gateway_access_enable 2>/dev/null
  printf '%s\n' "$owned" > "$SPARK_CONFIG_DIR/serve.json"; : > "$SPARK_CONFIG_DIR/serve.calls"
  gateway_access_disable
  [[ "$(cat "$SPARK_CONFIG_DIR/serve.calls")" == *'serve --https=443 --set-path /spark off'*'serve --https=443 off'* ]]
}
publication_failure() {
  gateway_prepare_runtime vllm
  gateway_sync() { return 0; }
  gateway_model_routed() { return 1; }
  ! gateway_publish_model vllm Org/A 1
  local output
  output=$(gateway_publish_model vllm Org/A 0)
  [[ "$output" == *pending* ]]
}
client_scope() {
  gateway_prepare_runtime vllm
  WORKSPACE_ENV_FILE="$SPARK_CONFIG_DIR/workspace.env"
  printf 'HERMES_LITELLM_BASE_URL=https://external.example/v1\nCOMPATIBLE_API_KEY=external-key\n' > "$WORKSPACE_ENV_FILE"
  workspace_read_env() { gateway_env_get "$1" "$WORKSPACE_ENV_FILE"; }
  workspace_set_env_key() { gateway_env_set "$1" "$2" "$WORKSPACE_ENV_FILE"; }
  workspace_hermes_running() { return 1; }
  workspace_hermes_running_container_name() { return 1; }
  # A NemoHermes install is rebuilt; the Spark sandbox only needs a new key in OpenShell.
  workspace_hermes_legacy() { return 0; }
  gateway_sync_clients
  [[ "$(workspace_read_env COMPATIBLE_API_KEY)" == external-key ]]
  gateway_env_set HERMES_LITELLM_BASE_URL http://127.0.0.1:4000/v1 "$WORKSPACE_ENV_FILE"
  gateway_sync_clients
  [[ "$(workspace_read_env COMPATIBLE_API_KEY)" != "$(gateway_auth_key)" ]]
  # A successful status command does not prove the sandbox is running.
  nemohermes() { return 0; }
  workspace_hermes_running() { return 0; }
  nemohermes_rebuild_with_workspace_env() { touch "$SPARK_CONFIG_DIR/rebuilt"; }
  gateway_sync_clients
  [[ ! -f "$SPARK_CONFIG_DIR/rebuilt" ]]
  workspace_hermes_running_container_name() { printf 'hermes-running\n'; }
  gateway_sync_clients
  [[ -f "$SPARK_CONFIG_DIR/rebuilt" ]]
  rm "$SPARK_CONFIG_DIR/rebuilt"
  gateway_sync_clients
  [[ ! -f "$SPARK_CONFIG_DIR/rebuilt" ]]
  workspace_hermes_legacy() { return 1; }
  openshell() { printf 'spark-litellm openai 1 1\n'; }
  workspace_hermes_ensure_inference_provider() { touch "$SPARK_CONFIG_DIR/provider-updated"; }
  gateway_sync_clients
  [[ -f "$SPARK_CONFIG_DIR/provider-updated" && ! -f "$SPARK_CONFIG_DIR/rebuilt" ]]
}
verified_access() {
  gateway_prepare_runtime vllm
  tailscale() { printf '%s\n' '{"Self":{"DNSName":"gx.test.ts.net.","TailscaleIPs":["100.64.0.1"]},"Peer":{"a":{"HostName":"allowed","TailscaleIPs":["100.64.0.2"]},"b":{"HostName":"denied","TailscaleIPs":["100.64.0.3"]}}}'; }
  gateway_save_config '{"enabled":true,"port":4000,"providers":{},"access":{"enabled":true,"sources":["100.64.0.2"],"port":443}}'
  gateway_wait_ready() { return 0; }
  ssh() {
    local input
    input=$(cat)
    local command="${!#}"
    printf '%s' "$command" | python3 -c 'import ast, shlex, sys; command=shlex.split(sys.stdin.read()); assert command[:2]==["python3","-c"]; ast.parse(command[2])'
    [[ "$*" != *"$(gateway_auth_key)"* ]]
    printf '%s\n' "$input" | jq -e '.url=="https://gx.test.ts.net/v1" and ((.mode=="allowed" and (.token|startswith("sk-"))) or (.mode=="denied" and (has("token")|not)))' >/dev/null
  }
  gateway_access_verify --allowed allowed --denied denied
  jq -e '.access.policy_status=="verified" and (.access.verified_at|type)=="string"' "$GATEWAY_CONFIG" >/dev/null
  ssh() { cat >/dev/null; return 1; }
  ! gateway_access_verify --allowed allowed --denied denied
  jq -e '.access.policy_status=="pending"' "$GATEWAY_CONFIG" >/dev/null
}
setup_persistence() {
  gateway_save_config '{"enabled":true,"port":4321,"protected":false,"main":{"provider":"vllm","model":"Org/B"},"providers":{"openai":{"enabled":true,"models":["account-model"]}}}'
  gateway_env_set OPENAI_API_KEY test-only
  gateway_auth_ensure
  local key
  key=$(gateway_auth_key)
  gateway_start() { return 0; }
  gateway_status() { return 0; }
  gateway_setup_local --yes
  [[ "$key" == "$(gateway_auth_key)" ]]
  jq -e '.port==4321 and .protected==false and .main.model=="Org/B" and .providers.openai.models==["account-model"]' "$GATEWAY_CONFIG" >/dev/null
  ! gateway_protected
}
remote_setup_target() {
  local SETUP_TARGET=remote TGT_OS=Linux TGT_BACKEND=vllm
  ctx_run() { return 0; }
  remote_in() { printf '%s\n' "$*" > "$SPARK_CONFIG_DIR/remote.command"; }
  gateway_save_config() { return 1; }
  step_gateway 1 0
  [[ "$(cat "$SPARK_CONFIG_DIR/remote.command")" == '"$HOME/.local/bin/spark" gateway setup --yes' ]]
  [[ ! -f "$GATEWAY_CONFIG" && ! -f "$(gateway_secrets_path)" ]]
}
callback_and_permissions() {
  gateway_capabilities() { return 0; }
  docker() {
    local script argument
    for argument in "$@"; do script="$argument"; done
    printf '%s' "$script" | FAKE_AUTH_DIR="$(gateway_oauth_dir xai)" python3 "$ROOT/tests/fixtures/oauth_callback.py"
  }
  SPARK_OS=Linux
  export FAKE_CALLBACK_PORT=59999
  ! gateway_login xai
  [[ ! -f "$(gateway_oauth_dir xai)/auth.json" ]]
  export FAKE_CALLBACK_PORT=56121
  gateway_login xai
  private_mode "$(gateway_oauth_dir xai)" 700
  private_mode "$(gateway_oauth_dir xai)/auth.json" 600
  gateway_save_config '{"enabled":true,"port":4000,"providers":{"xai":{"enabled":true,"auth":"oauth"}}}'
  gateway_running_state() { return 1; }
  gateway_logout xai
  [[ ! -f "$(gateway_oauth_dir xai)/auth.json" ]]
  jq -e '.providers.xai.enabled==false' "$GATEWAY_CONFIG" >/dev/null
}
anonymous_rollback_forbidden() {
  gateway_prepare_runtime vllm
  printf 'general_settings:\n  master_key: null\n' > "$SPARK_CONFIG_DIR/litellm_config.yaml"
  gateway_running_state() { return 0; }
  gateway_api_ready() { return 1; }
  docker() { return 0; }
  gateway_start_container() { printf 'start\n' >> "$SPARK_CONFIG_DIR/starts"; return 1; }
  ! gateway_sync
  [[ "$(wc -l < "$SPARK_CONFIG_DIR/starts" | tr -d ' ')" == 1 ]]
  grep -q 'master_key: os.environ/LITELLM_MASTER_KEY' "$SPARK_CONFIG_DIR/litellm_config.yaml"
}
concurrent_registry() {
  gateway_prepare_runtime vllm
  gateway_register_ollama alpha & local first=$!
  gateway_register_ollama beta & local second=$!
  local first_status=0 second_status=0
  wait "$first" || first_status=$?
  wait "$second" || second_status=$?
  if [[ "$first_status" != 0 || "$second_status" != 0 ]]; then
    printf 'Registry writers exited with %s and %s\n' "$first_status" "$second_status" >&2
    return 1
  fi
  jq -e '.providers.ollama.models==["alpha","beta"]' "$GATEWAY_CONFIG" >/dev/null ||
    { printf 'Concurrent registry lost a model\n' >&2; return 1; }
  [[ ! -d "$SPARK_CONFIG_DIR/gateway.lock" ]] ||
    { printf 'Concurrent registry left its lock behind\n' >&2; return 1; }
}
migration_cleanup_verified() {
  gateway_prepare_runtime vllm
  local original=$'previous routes\ngeneral_settings:\n  master_key: os.environ/LITELLM_MASTER_KEY'
  printf '%s\n' "$original" > "$SPARK_CONFIG_DIR/litellm_config.yaml"
  gateway_save_config '{"enabled":true,"port":4000,"providers":{"openai":{"enabled":true,"api_key":"old-test-key","models":["Old"]}}}'
  gateway_auth_ensure
  [[ -f "$SPARK_CONFIG_DIR/gateway-migration/gateway.env" ]]
  gateway_save_config "$(gateway_load_config | jq '.providers.openai.models=["New"]')"
  list_managed_containers() { :; }
  gateway_running_state() { return 0; }
  gateway_api_ready() { return 1; }
  docker() { [[ "$1" != inspect ]] || printf 'sha256:previous\n'; }
  gateway_wait_ready() { return 0; }
  gateway_sync_clients() { return 0; }
  gateway_start_container() { [[ "${GATEWAY_RESTORE_IMAGE:-}" == sha256:previous ]]; }
  ! gateway_sync
  [[ ! -d "$SPARK_CONFIG_DIR/gateway-migration" ]]
  jq -e '.providers.openai.models==["Old"] and (.providers.openai|has("api_key")|not)' "$GATEWAY_CONFIG" >/dev/null
  [[ "$(gateway_env_get OPENAI_API_KEY)" == old-test-key ]]
  # A subsequent successful migration also removes its recovery copy.
  gateway_save_config '{"enabled":true,"port":4000,"providers":{"openai":{"enabled":true,"api_key":"new-test-key","models":["New"]}}}'
  gateway_auth_ensure
  gateway_start_container() { return 0; }
  gateway_sync
  [[ ! -d "$SPARK_CONFIG_DIR/gateway-migration" ]]
}
migration_retains_failed_recovery() {
  gateway_prepare_runtime vllm
  printf 'general_settings:\n  master_key: os.environ/LITELLM_MASTER_KEY\n' > "$SPARK_CONFIG_DIR/litellm_config.yaml"
  gateway_save_config '{"enabled":true,"port":4000,"providers":{"openai":{"enabled":true,"api_key":"test-key","models":["Old"]}}}'
  gateway_auth_ensure
  list_managed_containers() { :; }
  gateway_running_state() { return 0; }
  gateway_api_ready() { return 1; }
  gateway_start_container() { return 1; }
  docker() { return 0; }
  ! gateway_sync
  [[ -f "$SPARK_CONFIG_DIR/gateway-migration/gateway.json" ]]
}
remote_oauth_no_tunnel() {
  local controller="$SPARK_CONFIG_DIR" remote_root="$SPARK_CONFIG_DIR/remote" out
  gateway_capabilities() { return 0; }
  gateway_login_local() {
    local dir
    dir=$(gateway_oauth_dir "$1"); mkdir -p "$dir"
    printf '%s\n' '{"access_token":"local-secret-test","refresh_token":"refresh-secret-test","token_endpoint":"https://auth.x.ai/oauth/token"}' > "$dir/auth.json"
  }
  docker() { return 0; }
  ssh() {
    [[ "$*" != *'-L'* && "$*" != *'local-secret-test'* && "$*" == *'gateway import-session xai'* ]]
    SPARK_CONFIG_DIR="$remote_root" GATEWAY_CONFIG="$remote_root/gateway.json" gateway_import_session xai
  }
  out=$(gateway_login_remote xai admin@gx10)
  [[ "$out" != *local-secret-test* && -f "$remote_root/oauth/xai/auth.json" ]]
  private_mode "$remote_root/oauth/xai/auth.json" 600
  [[ -z "$(find "$controller" -maxdepth 1 -name 'oauth-transfer.*')" && ! -d "$controller/oauth" ]]
}
headless_oauth_guidance() {
  SSH_CONNECTION='100.64.0.2 1234 100.64.0.1 22' gateway_login_local xai > "$SPARK_CONFIG_DIR/headless.out" 2>&1 && return 1
  grep -q -- '--remote USER@SERVER' "$SPARK_CONFIG_DIR/headless.out"
  ! grep -q -- 'ssh -N\|-L 56121' "$SPARK_CONFIG_DIR/headless.out"
}
oauth_refresh_stopped_before_replace() {
  gateway_save_config '{"enabled":true,"port":4000,"providers":{"xai":{"enabled":true,"auth":"oauth"}}}'
  local session_path
  session_path="$(gateway_oauth_dir xai)/auth.json"
  mkdir -p "$(dirname "$session_path")"
  printf '%s\n' '{"access_token":"old-account"}' > "$session_path"
  gateway_capabilities() { return 0; }
  gateway_running_state() { return 0; }
  docker() { [[ "$1" != stop ]] || grep -q old-account "$session_path"; }
  gateway_sync_locked() { grep -q new-account "$session_path"; }
  printf '%s\n' '{"access_token":"new-account","refresh_token":"refresh-test","token_endpoint":"https://auth.x.ai/oauth/token"}' | gateway_import_session xai
  grep -q new-account "$session_path"
  private_mode "$session_path" 600
  [[ -z "$(find "$(dirname "$session_path")" -name '*.tmp.*')" ]]
}
decision_route_lifecycle() {
  gateway_save_config '{"enabled":true,"main":{"provider":"vllm","model":"Org/Chat"},"providers":{"vllm":{"enabled":true}}}'
  list_managed_containers() { printf 'chat\tOrg/Chat\t8000\t20\t15\t5\ndecision\tOrg/Decision\t8001\t14\t10\t2\n'; }
  model_api_kind() { [[ "$1" != decision ]] && printf chat || printf systemone; }
  local yaml
  yaml=$(gateway_generate_litellm_yaml)
  [[ "$yaml" == *'vllm/Org/Chat'* && "$yaml" == *'"model_name":"systemone/Org/Decision"'* &&
    "$yaml" == *'"model":"typesafe/Org/Decision"'* && "$yaml" == *'"api_base":"http://localhost:8001"'* &&
    "$yaml" == *'"mode":"decisions"'* && "$yaml" == *'"drop_params":false'* &&
    "$yaml" != *'openai/Org/Decision'* && "$yaml" == *'model_name: "main"'* ]]
  [[ "$(gateway_model_prefix vllm Org/Decision)" == systemone ]]
  list_managed_containers() { printf 'chat\tOrg/Chat\t8000\n'; }
  yaml=$(gateway_generate_litellm_yaml)
  [[ "$yaml" != *'Org/Decision'* && "$yaml" == *'model_name: "main"'* ]]
  jq -e '.main.model=="Org/Chat"' "$GATEWAY_CONFIG" >/dev/null
}
decision_route_smoke() {
  gateway_save_config '{"enabled":true,"port":4000,"providers":{"vllm":{"enabled":true}}}'
  list_managed_containers() { printf 'decision\tOrg/Decision\t8001\n'; }
  model_api_kind() { printf systemone; }
  gateway_curl() {
    local arg payload=''
    while [[ $# -gt 0 ]]; do
      arg="$1"; shift
      if [[ "$arg" == --data ]]; then payload="$1"; shift; fi
    done
    [[ "$arg" == 'http://127.0.0.1:4000/v1/systemone' ]]
    jq -e '.model=="systemone/Org/Decision" and .questions.ready.type=="noul" and (.messages==null)' <<<"$payload" >/dev/null
    printf '{"answers":{"ready":{"noul":0.9}}}'
  }
  gateway_route_smoke vllm Org/Decision
  gateway_curl() { printf '{"answers":{"ready":{"noul":2}}}'; }
  ! gateway_route_smoke vllm Org/Decision
}
decision_capability_required() {
  gateway_save_config '{"enabled":true,"providers":{"vllm":{"enabled":true}}}'
  list_managed_containers() { printf 'decision\tOrg/Decision\t8001\n'; }
  model_api_kind() { printf systemone; }
  gateway_capabilities() { [[ "$1" == keys ]]; }
  ! gateway_preflight
}
decision_status_contract() {
  BACKEND=vllm
  list_managed_containers() { printf 'decision\tOrg/Decision\t8001\t14\t10\t2\n'; }
  model_api_kind() { printf systemone; }
  model_api_ready() { [[ "$1" == 8001 && "$2" == systemone ]]; }
  gateway_curl() { printf '{"data":[{"id":"systemone/Org/Decision"}]}'; }
  container_current_gb() { printf 12; }
  container_peak_gb() { printf 14; }
  engine_memory_json() { printf null; }
  status_models_json | jq -e '.[0] | .api=="systemone" and .state=="ready" and
    .endpoint=="http://localhost:8001/v1/systemone" and .gateway_model=="systemone/Org/Decision" and
    .gateway_routed==true and .reserved_gb==14' >/dev/null
  [[ "$(reserved_budget_gb)" == 14.0 ]]
}
check 'decision routes coexist with chat main and disappear when stopped' decision_route_lifecycle
check 'decision publication uses typed inference and validates probabilities' decision_route_smoke
check 'old LiteLLM images cannot publish decision routes' decision_capability_required
check 'decision status exposes the correct endpoint and memory reservation' decision_status_contract
check 'provider secret file stays private; no persisted master and no dotenv injection' token_persistence
check 'database startup refuses foreign resources and network exposure' database_ownership
check 'uninstall refuses foreign resources and retains hashes without purge' database_uninstall_scope
check 'legacy API keys migrate privately with recoverable config' migrate
check 'multiple model ports, stopped routes and main preservation' route_lifecycle
check 'vLLM routes target the served model name' served_name_routes
check 'API/OAuth selection, model preservation and capability rejection' provider_modes
check 'Docker credentials are file based; OAuth wins over stale xAI key' container_secrets
check 'failed synchronization restores routes and releases lock' sync_recovery
check 'unchanged routes avoid restarting the gateway' unchanged_sync
check 'node resolution includes IPv6 and generates allow/deny policy tests' node_policy
check 'Serve ownership prevents overwrites and preserves unrelated ports' serve_ownership
check 'missing supervised route fails; no-wait remains pending' publication_failure
check 'managed client tokens update; external endpoints retain credentials' client_scope
check 'SSH node verification keeps token out of argv; failure clears old evidence' verified_access
check 'setup preserves provider credentials, port, main and protection preference' setup_persistence
check 'remote setup configures the target; controller keeps no credentials' remote_setup_target
check 'xAI rejects fallback callback ports; login/logout preserve private permissions' callback_and_permissions
check 'failed migration never restores an anonymous gateway' anonymous_rollback_forbidden
check 'concurrent registry updates keep both routes and release their locks' concurrent_registry
check 'verified migration and verified rollback remove private backups' migration_cleanup_verified
check 'unverified recovery retains its private backup' migration_retains_failed_recovery
check 'remote OAuth transfers credentials via stdin and removes local temporary sessions' remote_oauth_no_tunnel
check 'headless OAuth requests local browser login without creating a tunnel' headless_oauth_guidance
check 'OAuth refresh stops before another account session is installed' oauth_refresh_stopped_before_replace
printf '%s gateway checks passed\n' "$passed"
