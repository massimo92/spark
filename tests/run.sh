#!/usr/bin/env bash
# Based on spark by Massimo Angelini - https://github.com/massimo92/spark
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SPARK="${ROOT_DIR}/spark"
SPARK_VERSION="$(sed -n 's/^VERSION="\([^"]*\)"/\1/p' "$SPARK" | head -1)"

# These tests target the vLLM/NVIDIA path; default detection to it so the no-GPU CI
# runners don't fall through to the Ollama backend. Backend-specific tests override
# SPARK_BACKEND/SPARK_ACCEL inline, or clear them per-invocation with `env -u`.
export SPARK_GATEWAY_READY_ATTEMPTS=1
export SPARK_BACKEND="${SPARK_BACKEND:-vllm}"
export SPARK_ACCEL="${SPARK_ACCEL:-cuda-unified}"

passed=0
failed=0

test_suite="${SPARK_TEST_SUITE:-all}"
test_shard_total="${SPARK_TEST_SHARD_TOTAL:-1}"
test_shard_index="${SPARK_TEST_SHARD_INDEX:-0}"
test_list_only="${SPARK_TEST_LIST_ONLY:-0}"
discovered=0
eligible=0
selected=0

case "$test_suite" in
  all|portability) ;;
  *) printf "Unknown SPARK_TEST_SUITE: %s\n" "$test_suite" >&2; exit 2 ;;
esac
[[ "$test_shard_total" =~ ^[1-9][0-9]*$ ]] || {
  printf "SPARK_TEST_SHARD_TOTAL must be a positive integer\n" >&2
  exit 2
}
[[ "$test_shard_index" =~ ^[0-9]+$ ]] && (( test_shard_index < test_shard_total )) || {
  printf "SPARK_TEST_SHARD_INDEX must be between 0 and total - 1\n" >&2
  exit 2
}
[[ "$test_list_only" == "0" || "$test_list_only" == "1" ]] || {
  printf "SPARK_TEST_LIST_ONLY must be 0 or 1\n" >&2
  exit 2
}

make_fake_bin() {
  local dir="$1"
  mkdir -p "$dir"
  # Existing runtime fixtures represent an authenticated installation.
  local fixture_config="${dir%/bin}/home/.config/spark"
  mkdir -p "$fixture_config"; chmod 700 "$fixture_config"
  printf 'LITELLM_MASTER_KEY=sk-%064d\n' 1 > "$fixture_config/gateway.env"
  chmod 600 "$fixture_config/gateway.env"

  cat > "${dir}/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
args="$*"
dsh_state="$HOME/.config/spark/workspace/dsh/state"
case "${1:-}" in
  --version)
    echo "Docker version 29.4.3, build fake"
    ;;
  info)
    exit "${FAKE_DOCKER_INFO_EXIT:-1}"
    ;;
  compose)
    shift
    [[ -n "${FAKE_COMPOSE_FILE:-}" ]] && printf '%s\n' "$*" >> "${FAKE_COMPOSE_FILE}"
    case "$*" in
      version) exit "${FAKE_COMPOSE_VERSION_EXIT:-0}" ;;
      *" ps --services --status running"*) [[ -n "${FAKE_COMPOSE_SERVICES:-}" ]] && printf '%b' "${FAKE_COMPOSE_SERVICES}" || true ;;
      *" ps "*|*" ps") [[ -n "${FAKE_COMPOSE_PS:-}" ]] && printf '%b' "${FAKE_COMPOSE_PS}" || true ;;
      *" config --quiet"*) exit "${FAKE_COMPOSE_CONFIG_EXIT:-0}" ;;
      *" up -d"*|*" up"*) exit "${FAKE_COMPOSE_UP_EXIT:-0}" ;;
      *exec*)
        stdin_payload=""
        if [[ ! -t 0 && "${FAKE_DOCKER_READ_STDIN:-1}" == "1" ]]; then
          stdin_payload=$(cat || true)
        fi
        match_payload="$*
${stdin_payload}"
        if [[ -n "${FAKE_COMPOSE_EXEC_FILE:-}" ]]; then
          printf '%s\n' "$*" >> "${FAKE_COMPOSE_EXEC_FILE}"
          [[ -n "$stdin_payload" ]] && printf '%s\n' "$stdin_payload" >> "${FAKE_COMPOSE_EXEC_FILE}"
        fi
        case "$match_payload" in
          *"/app/vikunja/vikunja doctor"*) printf '%b' "${FAKE_VIKUNJA_DOCTOR_OUTPUT:-}"; exit "${FAKE_VIKUNJA_DOCTOR_EXIT:-0}" ;;
          *"pg_roles WHERE rolname='vikunja'"*) [[ "${FAKE_PG_ROLE_VIKUNJA:-1}" == "1" ]] && printf '1\n' ;;
          *"pg_roles WHERE rolname='n8n'"*) [[ "${FAKE_PG_ROLE_N8N:-1}" == "1" ]] && printf '1\n' ;;
          *"pg_database WHERE datname='vikunja'"*) [[ "${FAKE_PG_DB_VIKUNJA:-1}" == "1" ]] && printf '1\n' ;;
          *"pg_database WHERE datname='n8n'"*) [[ "${FAKE_PG_DB_N8N:-1}" == "1" ]] && printf '1\n' ;;
          *"CREATE USER vikunja"*|*"ALTER USER vikunja"*|*"CREATE DATABASE vikunja"*|*"ALTER DATABASE vikunja"*) exit 0 ;;
          *"CREATE USER n8n"*|*"ALTER USER n8n"*|*"CREATE DATABASE n8n"*|*"ALTER DATABASE n8n"*) exit 0 ;;
          *"n8n user-management:reset"*) exit "${FAKE_N8N_USER_RESET_EXIT:-0}" ;;
          *"n8n --version"*) printf '%s\n' "${FAKE_N8N_VERSION:-2.30.5}" ;;
          *"n8n license:info"*)
            if [[ "${FAKE_N8N_FOLDERS:-1}" == "1" ]]; then
              printf '%s\n' 'features: {"planName":"Registered Community","feat:folders":true}'
            else
              printf '%s\n' 'features: {"planName":"Community"}'
            fi ;;
          *"FROM folder f JOIN project p"*)
            if [[ "${FAKE_N8N_FOLDER_DB_MATCH:-1}" == "1" || ( -n "${FAKE_N8N_FOLDER_MARKER:-}" && -e "${FAKE_N8N_FOLDER_MARKER}" ) ]]; then
              printf '1|1\n'
            else
              printf '0|0\n'
            fi ;;
          *"bcryptjs"*) printf '%s\n' "${FAKE_N8N_PASSWORD_HASH:-\$2b\$10\$12345678901234567890123456789012345678901234567890123}" ;;
          *"user reset-password "*) exit "${FAKE_VIKUNJA_PASSWORD_RESET_EXIT:-0}" ;;
          *"user create -u "*)
            if [[ -n "${FAKE_VIKUNJA_CREATED_USER_FILE:-}" ]]; then
              printf '%s\n' "$*" > "$FAKE_VIKUNJA_CREATED_USER_FILE"
            fi
            exit 0 ;;
          *"pg_dump -U vikunja vikunja"*) printf '%s\n' "-- vikunja dump" ;;
          *"pg_dump -U n8n n8n"*) printf '%s\n' "-- n8n dump" ;;
          *"user list -e "*) exit 2 ;;
          *"user list"*)
            if [[ -n "${FAKE_VIKUNJA_USER_LIST_READY_AFTER:-}" ]]; then
              count_file="${FAKE_VIKUNJA_USER_LIST_COUNT_FILE:-/tmp/spark-fake-vikunja-user-list-count}"
              count=0
              [[ -f "$count_file" ]] && count=$(cat "$count_file")
              count=$((count + 1))
              printf '%s\n' "$count" > "$count_file"
              if [[ "$count" -lt "$FAKE_VIKUNJA_USER_LIST_READY_AFTER" ]]; then
                exit 2
              fi
            fi
            printf '%b' "${FAKE_VIKUNJA_USER_LIST:-| 1 | massimo | m@example.com | active |\n| 2 | hermes | hermes@spark.invalid | active |\n}"
            if [[ -n "${FAKE_VIKUNJA_CREATED_USER_FILE:-}" && -f "$FAKE_VIKUNJA_CREATED_USER_FILE" ]]; then
              created=$(cat "$FAKE_VIKUNJA_CREATED_USER_FILE")
              username=$(sed -n 's/.* -u \([^ ]*\).*/\1/p' <<< "$created")
              email=$(sed -n 's/.* -e \([^ ]*\).*/\1/p' <<< "$created")
              printf '| 9 | %s | %s | active |\n' "$username" "$email"
            fi
            ;;
        esac
        exit "${FAKE_COMPOSE_EXEC_EXIT:-0}" ;;
      *" cp vikunja:/tmp/vikunja.zip "*)
        dest="${*: -1}"
        mkdir -p "$(dirname "$dest")"
        printf '%s\n' "fake-vikunja-zip" > "$dest"
        exit 0 ;;
      *" logs "*) [[ -n "${FAKE_COMPOSE_LOGS:-}" ]] && printf '%b' "${FAKE_COMPOSE_LOGS}" ;;
      *) ;;
    esac
    ;;
  image)
    if [[ "${2:-}" == "inspect" ]]; then
      if [[ "${FAKE_DOCKER_IMAGE_EXISTS:-1}" == "0" && \
            ( -z "${FAKE_DOCKER_BUILD_FILE:-}" || ! -s "${FAKE_DOCKER_BUILD_FILE}" ) ]]; then
        exit 1
      fi
      case "$args" in
        *"{{.Id}}"*) printf '%s\n' "${FAKE_DOCKER_IMAGE_ID:-sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}" ;;
        *"Config.Entrypoint"*) printf '%s\n' "${FAKE_DOCKER_ENTRYPOINT_JSON:-[\"vllm\",\"serve\"]}" ;;
        *)
          if [[ -n "${FAKE_DOCKER_LOCAL_DIGEST:-}" ]]; then
            printf '%s@%s\n' "${*: -1}" "$FAKE_DOCKER_LOCAL_DIGEST"
          fi ;;
      esac
    elif [[ "${2:-}" == "rm" ]]; then
      exit 0
    else
      exit 0
    fi
    ;;
  buildx)
    [[ -n "${FAKE_DOCKER_REMOTE_OUTPUT:-${FAKE_DOCKER_REMOTE_DIGEST:-}}" ]] || exit 1
    printf '%b\n' "${FAKE_DOCKER_REMOTE_OUTPUT:-$FAKE_DOCKER_REMOTE_DIGEST}"
    ;;
  build)
    [[ -n "${FAKE_DOCKER_BUILD_FILE:-}" ]] && printf '%s\n' "$args" >> "$FAKE_DOCKER_BUILD_FILE"
    exit "${FAKE_DOCKER_BUILD_EXIT:-0}"
    ;;
  images)
    [[ -n "${FAKE_DOCKER_IMAGE:-}" ]] && printf '%b\n' "${FAKE_DOCKER_IMAGE}"
    ;;
  ps)
    # Managed-container listing (TSV rows via FAKE_MANAGED); plain name listing otherwise.
    if [[ "$args" == *"label=spark.api=ocr"* ]]; then
      if [[ -n "${FAKE_OCR_STATE:-}" ]]; then printf 'spark-vllm-ocr\n'
      elif [[ -f "$HOME/.config/spark/test-launched-models.tsv" ]]; then
        awk -F '\t' '$7=="ocr"{print $1}' "$HOME/.config/spark/test-launched-models.tsv"
      fi
    elif [[ "$args" == *"label=spark.managed=1"* ]]; then
      { [[ ! -f "$HOME/.config/spark/test-launched-models.tsv" ]] || cat "$HOME/.config/spark/test-launched-models.tsv";
        [[ -z "${FAKE_MANAGED:-}" ]] || printf '%b' "$FAKE_MANAGED";
      } | awk -F '\t' '!seen[$1]++'
    elif [[ "$args" == *"-q"* ]]; then
      [[ -n "${FAKE_DOCKER_IDS:-}" ]] && printf '%b' "${FAKE_DOCKER_IDS}"
    elif [[ "$args" == *'{{.Ports}}'* ]]; then
      [[ -n "${FAKE_DOCKER_PORTS:-}" ]] && printf '%b' "${FAKE_DOCKER_PORTS}"
    elif [[ "$args" == *'{{.Names}}'* ]]; then
      if [[ -f "$HOME/.config/spark/test-gateway-state" ]]; then
        [[ -z "${FAKE_NAMES:-}" ]] || printf '%b' "$FAKE_NAMES" | sed '/^spark-litellm$/d'
        [[ "$(cat "$HOME/.config/spark/test-gateway-state")" != 1 ]] || printf 'spark-litellm\n'
      else [[ -z "${FAKE_NAMES:-}" ]] || printf '%b' "$FAKE_NAMES"; fi
    fi
    ;;
  pull)
    [[ -n "${FAKE_DOCKER_PULL_FILE:-}" ]] && printf '%s\n' "${2:-}" >> "${FAKE_DOCKER_PULL_FILE}"
    exit "${FAKE_DOCKER_PULL_EXIT:-0}"
    ;;
  network)
    case "$args" in
      *"inspect openshell-docker"*) printf '%s\n' "${FAKE_OPENSHELL_BRIDGE_IP:-172.19.0.1}" ;;
    esac
    ;;
  run)
    if [[ "$args" == *"--name spark-dsh "* ]]; then
      printf 'true\n' >"$dsh_state/test-container"
      printf 'dsh web: %s?token=test-token\n' "$(jq -r '.url' "$dsh_state/../settings.json")" >"$dsh_state/launch.log"
      exit 0
    fi
    # Capability/migration helpers are not model launch attempts or initializers.
    if [[ "$args" == *'from litellm.proxy._types import GenerateKeyRequest'* || "$args" == *'"prisma", "migrate", "deploy"'* ]]; then exit 0; fi
    if [[ "${FAKE_DOCKER_RUN_EXIT:-0}" == 0 ]]; then
      if [[ "$args" == *"--name spark-litellm "* ]]; then printf '1\n' > "$HOME/.config/spark/test-gateway-state"; fi
      if [[ "$args" == *"--label spark.managed=1"* ]]; then
        model='' port='' name='' instance='' previous=''
        for arg in "$@"; do
          [[ "$previous" != --name ]] || name="$arg"
          case "$arg" in
            spark.model=*) model="${arg#spark.model=}" ;;
            spark.port=*) port="${arg#spark.port=}" ;;
            spark.instance=*) instance="${arg#spark.instance=}" ;;
          esac
          previous="$arg"
        done
        printf '%s\t%s\t%s\t1\t1\t0\t%s\n' "$name" "$model" "$port" "$instance" >> "$HOME/.config/spark/test-launched-models.tsv"
      fi
    fi
    if [[ "$args" == *"--entrypoint"* && "$args" == *SPARK_BUNDLE_DIR=* && -n "${FAKE_INITIALIZER_CONFIG:-}" ]]; then
      root="" mount="" prev=""
      for arg in "$@"; do
        [[ "$prev" != "-v" || "$arg" != *":/tmp/huggingface" ]] || mount="${arg%:/tmp/huggingface}"
        case "$arg" in SPARK_BUNDLE_DIR=*) root="${arg#SPARK_BUNDLE_DIR=/tmp/huggingface}" ;; esac
        prev="$arg"
      done
      [[ -n "${FAKE_INITIALIZER_FILE:-}" ]] && printf '%s\n' "$args" >> "$FAKE_INITIALIZER_FILE"
      [[ "${FAKE_INITIALIZER_EXIT:-0}" == "0" ]] || exit "$FAKE_INITIALIZER_EXIT"
      mkdir -p "${mount}${root}/model"
      printf '%s\n' "$FAKE_INITIALIZER_CONFIG" > "${mount}${root}/model/config.json"
      exit 0
    fi
    [[ -n "${FAKE_DOCKER_ARGS_FILE:-}" ]] && printf '%s\n' "$args" >> "${FAKE_DOCKER_ARGS_FILE}"
    exit "${FAKE_DOCKER_RUN_EXIT:-0}"
    ;;
  stop|rm|rename)
    if [[ "${*: -1}" == spark-dsh ]]; then
      if [[ "$1" == stop ]]; then printf 'false\n' >"$dsh_state/test-container"; else rm -f "$dsh_state/test-container"; fi
      exit 0
    fi
    if [[ "${FAKE_DOCKER_STOP_EXIT:-0}" == 0 && -f "$HOME/.config/spark/test-launched-models.tsv" ]]; then
      for name in "${@:2}"; do
        awk -F '\t' -v n="$name" '$1!=n' "$HOME/.config/spark/test-launched-models.tsv" > "$HOME/.config/spark/test-models.tmp"
        mv "$HOME/.config/spark/test-models.tmp" "$HOME/.config/spark/test-launched-models.tsv"
      done
    fi
    if [[ "$args" == *"spark-litellm"* && "${FAKE_DOCKER_STOP_EXIT:-0}" == 0 ]]; then printf '0\n' > "$HOME/.config/spark/test-gateway-state"; fi
    [[ -n "${FAKE_DOCKER_STOP_FILE:-}" ]] && printf '%s\n' "$args" >> "${FAKE_DOCKER_STOP_FILE}"
    exit "${FAKE_DOCKER_STOP_EXIT:-0}"
    ;;
  inspect)
    if [[ "${*: -1}" == spark-dsh ]]; then
      [[ -f "$dsh_state/test-container" ]] || exit 1
      case "$args" in
        *io.spark.dsh.owner*) printf '%s' "$HOME/.config/spark" | shasum -a 256 | awk '{print $1}' ;;
        *State.Running*) cat "$dsh_state/test-container" ;;
        *'{{.Image}}'*) printf 'sha256:test-dsh\n' ;;
      esac
      exit 0
    fi
    if [[ "${2:-}" == spark-litellm-db ]]; then
      owner=$(printf '%s' "$HOME/.config/spark" | shasum -a 256 | awk '{print $1}')
      jq -nc --arg owner "$owner" '{Config:{Labels:{"io.spark.gateway-owner":$owner}},HostConfig:{NetworkMode:"none",PortBindings:{}},Mounts:[{Name:"spark-litellm-db-data",Destination:"/var/lib/postgresql/data"},{Name:"spark-litellm-db-socket",Destination:"/var/run/postgresql"}]}'
      exit 0
    fi
    [[ "$args" != *io.spark.auth-mode* ]] || { printf 'virtual-keys\n'; exit 0; }
    # FAKE_OCR_STATE: healthy, starting, unhealthy, crashing, or stopped; unset means not installed.
    if [[ "${*: -1}" == spark-vllm-ocr && "$args" == *State.Running*spark.port* ]]; then
      running=true restarts=0 started=$(date -u +%Y-%m-%dT%H:%M:%S.0Z)
      case "${FAKE_OCR_STATE:-healthy}" in
        stopped) running=false ;;
        crashing) restarts=3 ;;
        unhealthy) started=2020-01-01T00:00:00.0Z ;;
      esac
      printf '%s running %s %s 8801\n' "$running" "$restarts" "$started"
      exit 0
    fi
    if [[ "${*: -1}" == spark-vllm-ocr && "$args" == *spark.api* ]]; then printf 'ocr\n'; exit 0; fi
    if [[ -n "${FAKE_DOCKER_INSPECT_ALL_JSON:-}" && "$args" != *"{{"* ]]; then
      printf '%s\n' "$FAKE_DOCKER_INSPECT_ALL_JSON"
      exit 0
    fi
    if [[ -n "${FAKE_CONTAINER_INSPECT_JSON:-}" && "$args" != *"{{"* ]]; then
      printf '%s\n' "$FAKE_CONTAINER_INSPECT_JSON"
      exit 0
    fi
    # Adaptive-startup tests: vary by attempt (= number of `run` lines captured so far).
    _att=0
    [[ -n "${FAKE_DOCKER_ARGS_FILE:-}" && -f "${FAKE_DOCKER_ARGS_FILE}" ]] && _att=$(grep -c '^run .*--label spark.managed=1' "${FAKE_DOCKER_ARGS_FILE}" 2>/dev/null || echo 0)
    case "$args" in
      *State.Running*) echo "${FAKE_STATE_RUNNING:-true}" ;;
      *State.StartedAt*) echo "${FAKE_STARTED_AT:-}" ;;
      *State.Status*)
        # FAKE_RESTART_COUNT simulates a crash loop Docker keeps restarting: the container reads as
        # "running" between crashes and only RestartCount gives it away. FAKE_RETRY_VIA=restartcount
        # makes a FAKE_RETRY failure show up that way instead of as a "restarting" state.
        _st="${FAKE_STATE_STATUS:-running}" _rc="${FAKE_RESTART_COUNT:-0}"
        if [[ -n "${FAKE_RETRY:-}" ]]; then
          if [[ "${_att}" -gt 1 ]]; then _rc=0
          elif [[ "${FAKE_RETRY_VIA:-}" == restartcount ]]; then _st=running _rc="${FAKE_RESTART_COUNT:-1}"
          else _st=restarting; fi
        fi
        if [[ "$args" == *RestartCount* ]]; then echo "${_st} ${_rc}"; else echo "${_st}"; fi ;;
      *RestartCount*) echo "${FAKE_RESTART_COUNT:-0}" ;;
      *State.OOMKilled*)
        # Docker clears OOMKilled once it has restarted the container.
        if [[ "${FAKE_RETRY:-}" == "oom" && "${_att}" -le 1 && -z "${FAKE_RETRY_VIA:-}" ]]; then echo "true"
        else echo "${FAKE_OOMKILLED:-false}"; fi ;;
      *spark.max_model_len*) echo "${FAKE_DOCKER_MAX_MODEL_LEN:-65536}" ;;
      *Config.Cmd*) echo "${FAKE_DOCKER_CMD_JSON:-[\"Org/Model\",\"--enable-auto-tool-choice\",\"--tool-call-parser\",\"qwen3_coder\"]}" ;;
      *) [[ -n "${FAKE_DOCKER_INSPECT:-}" ]] && echo "${FAKE_DOCKER_INSPECT}" ;;
    esac
    ;;
  logs)
    [[ -z "${FAKE_DOCKER_LOGS_FILE:-}" ]] || printf '%s\n' "$args" >> "${FAKE_DOCKER_LOGS_FILE}"
    _att=0
    [[ -n "${FAKE_DOCKER_ARGS_FILE:-}" && -f "${FAKE_DOCKER_ARGS_FILE}" ]] && _att=$(grep -c '^run .*--label spark.managed=1' "${FAKE_DOCKER_ARGS_FILE}" 2>/dev/null || echo 0)
    if [[ "${FAKE_RETRY:-}" == "mamba" && "${_att}" -le 1 ]]; then
      echo "ValueError: max_num_seqs (100) exceeds available Mamba cache blocks (${FAKE_MAMBA_N:-64}). Lower max_num_seqs to at most ${FAKE_MAMBA_N:-64} or increase gpu_memory_utilization."
    elif [[ "${FAKE_RETRY:-}" == "kv-memory" && "${_att}" -le 1 ]]; then
      echo "ValueError: No available memory for the cache blocks. Try increasing gpu_memory_utilization."
    else
      [[ -n "${FAKE_DOCKER_LOGS:-}" ]] && echo "${FAKE_DOCKER_LOGS}"
    fi
    ;;
  events)
    # The OOM of a container Docker already restarted is only visible in the event stream.
    _att=0
    [[ -n "${FAKE_DOCKER_ARGS_FILE:-}" && -f "${FAKE_DOCKER_ARGS_FILE}" ]] && _att=$(grep -c '^run .*--label spark.managed=1' "${FAKE_DOCKER_ARGS_FILE}" 2>/dev/null || echo 0)
    if [[ "${FAKE_RETRY:-}" == "oom" && "${FAKE_RETRY_VIA:-}" == restartcount && "${_att}" -le 1 && "$args" == *"event=oom"* ]]; then
      echo "oom"
    fi
    ;;
  exec)
    [[ -n "${FAKE_DOCKER_EXEC_FILE:-}" ]] && printf '%s\n' "$args" >> "${FAKE_DOCKER_EXEC_FILE}"
    # cgroup memory reads for `spark status` live block.
    case "$args" in
      *'cat /run/spark/master-key'*) printf 'sk-%064d\n' 1 ;;
      *'SELECT token FROM'*'spark-clients'*) [[ ! -f "$HOME/.config/spark/test-client-hashes.json" ]] || jq -r '.[]' "$HOME/.config/spark/test-client-hashes.json" ;;
      *"grep -q 'NEMOCLAW_HERMES_DASHBOARD_HOST'"*) exit "${FAKE_HERMES_ENTRYPOINT_PATCHED_EXIT:-1}" ;;
      *"hermes.real dashboard --host 0[.]0[.]0[.]0"*) exit "${FAKE_HERMES_PUBLIC_BOUND_EXIT:-1}" ;;
      *memory.current*) [[ -n "${FAKE_MEM_CURRENT:-}" ]] && echo "${FAKE_MEM_CURRENT}" ;;
      *memory.peak*)    [[ -n "${FAKE_MEM_PEAK:-}" ]] && echo "${FAKE_MEM_PEAK}" ;;
    esac
    ;;
  manifest)
    exit 0
    ;;
  *)
    ;;
esac
EOF
  chmod +x "${dir}/docker"

  # nvidia-smi mock: FAKE_NVIDIA_SMI_EXIT=0 simulates a present GPU. FAKE_VRAM_MIB and
  # FAKE_GPU_NAME drive the discrete-vs-unified classification and the VRAM pool.
  cat > "${dir}/nvidia-smi" <<'EOF'
#!/usr/bin/env bash
args="$*"
case "$args" in
  *-L*)
    [[ "${FAKE_NVIDIA_SMI_EXIT:-1}" == "0" ]] && echo "GPU 0: ${FAKE_GPU_NAME:-NVIDIA Test} (UUID: GPU-0)"
    exit "${FAKE_NVIDIA_SMI_EXIT:-1}" ;;
  *memory.total*)
    [[ -n "${FAKE_VRAM_MIB:-}" ]] && echo "${FAKE_VRAM_MIB}"
    exit "${FAKE_NVIDIA_SMI_EXIT:-1}" ;;
  *--query-gpu=name*)
    [[ -n "${FAKE_GPU_NAME:-}" ]] && echo "${FAKE_GPU_NAME}"
    exit "${FAKE_NVIDIA_SMI_EXIT:-1}" ;;
  *--query-gpu=compute_cap*)
    [[ -n "${FAKE_COMPUTE_CAP:-}" ]] && echo "${FAKE_COMPUTE_CAP}"
    exit "${FAKE_NVIDIA_SMI_EXIT:-1}" ;;
  *--query-gpu=driver_version*)
    [[ -n "${FAKE_DRIVER_VERSION:-}" ]] && echo "${FAKE_DRIVER_VERSION}"
    exit "${FAKE_NVIDIA_SMI_EXIT:-1}" ;;
  *)
    exit "${FAKE_NVIDIA_SMI_EXIT:-1}" ;;
esac
EOF
  chmod +x "${dir}/nvidia-smi"

  cat > "${dir}/nvidia-ctk" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "${dir}/nvidia-ctk"

  cat > "${dir}/groups" <<'EOF'
#!/usr/bin/env bash
echo "${FAKE_GROUPS:-massimo docker}"
EOF
  chmod +x "${dir}/groups"

  cat > "${dir}/uv" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "${dir}/uv"

  cat > "${dir}/nvitop" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "${dir}/nvitop"

  # ollama mock: list/ps from FAKE_OLLAMA_LIST/FAKE_OLLAMA_PS; pull records to a file.
  cat > "${dir}/ollama" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  list) printf '%b' "${FAKE_OLLAMA_LIST:-}" ;;
  ps)   printf '%b' "${FAKE_OLLAMA_PS:-}" ;;
  pull) [[ -n "${FAKE_OLLAMA_PULL_FILE:-}" ]] && echo "$2" >> "${FAKE_OLLAMA_PULL_FILE}"
        exit "${FAKE_OLLAMA_PULL_EXIT:-0}" ;;
  stop) exit "${FAKE_OLLAMA_STOP_EXIT:-0}" ;;
  show) printf '%b' "${FAKE_OLLAMA_SHOW:-}" ;;
  --version|version) echo "ollama version 0.19.0" ;;
  *)    exit 0 ;;
esac
EOF
  chmod +x "${dir}/ollama"

  # curl mock: probes Ollama's :11434 (FAKE_OLLAMA_UP) and vLLM readiness at /v1/models
  # (FAKE_VLLM_READY, default ready so supervised launches don't block in tests).
cat > "${dir}/curl" <<'EOF'
#!/usr/bin/env bash
stdin_payload=""
[[ "$*" == *"@-"* || "$*" == *"--config -"* ]] && stdin_payload=$(cat || true)
args="$*
${stdin_payload}"
output_file=""
write_status=0
previous=""
for argument in "$@"; do
  [[ "$previous" == "-o" ]] && output_file="$argument"
  [[ "$previous" == "-w" ]] && write_status=1
  previous="$argument"
done
fake_n8n_response() {
  local body="$1" status="$2"
  if [[ -n "$output_file" ]]; then printf '%s\n' "$body" > "$output_file"; else printf '%s\n' "$body"; fi
  [[ "$write_status" == "1" ]] && printf '%s' "$status"
}
case "$args" in
  *"api.tailscale.com/api/v2/tailnet/-/vip-services/svc:dsh"*)
    [[ -n "${FAKE_DSH_SERVICE_LOG:-}" && "$stdin_payload" == *"Bearer fixture-services-token"* ]] || exit 1
    if [[ "$args" == *"-X GET"* ]]; then
      printf 'get\n' >> "$FAKE_DSH_SERVICE_LOG"
      if [[ -e "${FAKE_DSH_SERVICE_LOG}.registered" ]]; then
        printf '{"name":"svc:dsh","ports":["tcp:443"]}\n200'
      else
        printf '{}\n404'
      fi
    elif [[ "$args" == *"-X PUT"* && "$args" == *'{"name":"svc:dsh","ports":["tcp:443"]}'* ]]; then
      printf 'create\n' >> "$FAKE_DSH_SERVICE_LOG"
      : > "${FAKE_DSH_SERVICE_LOG}.registered"
      printf '\n204'
    else
      exit 1
    fi
    exit 0 ;;
  *"dsh."*"?token=test-token"*)
    printf 'HTTP/1.1 303 See Other\r\nSet-Cookie: dsh_session=test-cookie; Secure\r\n\r\n'
    exit 0 ;;
  *"dsh."*"/api/session/modelCatalog"*)
    jq -c '
      {result:{ok:true,value:{groups:[
        .[] | (select(.id == "llm-pi-ai" and .disabled != true),
          (.insert[]? | select(.id == "llm-pi-ai-protocols"))) |
        .config.providers | to_entries[] | {id:.key,models:.value.models}
      ]}}}
    ' "$HOME/.config/spark/workspace/dsh/state/cordis.patch.yml"
    exit $? ;;
  *"--resolve dsh."*".ts.net:443:"*)
    if [[ "$(cat "$HOME/.config/spark/workspace/dsh/state/test-serve")" == unix:* ]]; then
      printf 'HTTP/1.1 403 Forbidden\r\nX-Spark-DSH-Access: denied\r\n\r\n'
    else
      printf 'HTTP/1.1 401 Unauthorized\r\n\r\n'
    fi
    exit 0 ;;
  *'/user/info?user_id='*)
    user=spark-clients; [[ "$args" != *user_id=spark-managed* ]] || user=spark-managed
    printf '{"user_info":{"user_id":"%s","user_role":"internal_user"}}\n' "$user"; exit 0 ;;
  *'/key/generate'*)
    body=$(printf '%s\n' "$stdin_payload" | sed -n 's/^data = //p' | jq -r .)
    key=$(printf '%s' "$body" | jq -r .key)
    if [[ "$(printf '%s' "$body" | jq -r .user_id)" == spark-clients ]]; then
      hash=$(printf '%s' "$key" | shasum -a 256 | awk '{print $1}')
      printf '["%s"]\n' "$hash" > "$HOME/.config/spark/test-client-hashes.json"
    fi
    printf '{"key":"%s"}\n' "$key"; exit 0 ;;
  *'/key/list'*) [[ "$write_status" != 1 ]] || printf 403; exit 0 ;;
  *https://tasks.test-tailnet.ts.net/api/v1/info*) exit "${FAKE_TAILSCALE_VIKUNJA_EXIT:-0}" ;;
  *https://n8n.test-tailnet.ts.net/healthz*) exit "${FAKE_TAILSCALE_N8N_EXIT:-0}" ;;
  *https://hermes.test-tailnet.ts.net/*) exit "${FAKE_TAILSCALE_HERMES_EXIT:-0}" ;;
  *http://sparkbox.test-tailnet.ts.net:3456/api/v1/info*) exit "${FAKE_TAILSCALE_VIKUNJA_EXIT:-0}" ;;
  *http://sparkbox.test-tailnet.ts.net:5678/healthz*) exit "${FAKE_TAILSCALE_N8N_EXIT:-0}" ;;
  *http://sparkbox.test-tailnet.ts.net:18789/*) exit "${FAKE_TAILSCALE_HERMES_EXIT:-0}" ;;
  *:3456/api/v1/info*) exit "${FAKE_VIKUNJA_INFO_EXIT:-0}" ;;
  *:3456/api/v1/login*) echo '{"token":"jwt_human"}'; exit "${FAKE_VIKUNJA_LOGIN_EXIT:-0}" ;;
  *:3456/api/v1/routes*) echo '{"tasks":{"read_all":{},"create":{},"update":{},"delete":{}},"projects":{"read_all":{},"create":{},"update":{},"delete":{}},"comments":{"read_all":{},"create":{},"update":{},"delete":{}},"labels":{"read_all":{},"create":{},"update":{},"delete":{}},"webhooks":{"read_all":{},"create":{},"update":{},"delete":{}}}'; exit "${FAKE_VIKUNJA_ROUTES_EXIT:-0}" ;;
  *:3456/api/v1/tokens*) [[ -n "${FAKE_CURL_FILE:-}" ]] && printf '%s\n' "$*" >> "${FAKE_CURL_FILE}"; echo "{\"token\":\"${FAKE_VIKUNJA_CREATED_TOKEN:-vk_auto_hermes}\"}"; exit "${FAKE_VIKUNJA_TOKEN_CREATE_EXIT:-0}" ;;
  *:3456/api/v2/user/bots*)
    [[ -n "${FAKE_CURL_FILE:-}" ]] && printf '%s\n' "$args" >> "${FAKE_CURL_FILE}"
    if [[ "$args" == *"-X POST"* ]]; then
      if [[ -n "${FAKE_VIKUNJA_BOT_CREATE_JSON:-}" ]]; then echo "$FAKE_VIKUNJA_BOT_CREATE_JSON"; else echo '{"id":3,"username":"bot-hermes","name":"Hermes","bot_owner_id":1}'; fi
      exit "${FAKE_VIKUNJA_BOT_CREATE_EXIT:-0}"
    fi
    if [[ -n "${FAKE_VIKUNJA_BOTS_JSON:-}" ]]; then echo "$FAKE_VIKUNJA_BOTS_JSON"; else echo '{"items":[{"id":3,"username":"bot-hermes","name":"Hermes","bot_owner_id":1}]}'; fi
    exit "${FAKE_VIKUNJA_BOTS_EXIT:-0}" ;;
  *:3456/api/v2/tokens*)
    [[ -n "${FAKE_CURL_FILE:-}" ]] && printf '%s\n' "$args" >> "${FAKE_CURL_FILE}"
    echo "{\"token\":\"${FAKE_VIKUNJA_CREATED_TOKEN:-vk_auto_hermes}\"}"
    exit "${FAKE_VIKUNJA_TOKEN_CREATE_EXIT:-0}" ;;
  *:3456/api/v2/projects/*/users*)
    [[ -n "${FAKE_CURL_FILE:-}" ]] && printf '%s\n' "$args" >> "${FAKE_CURL_FILE}"
    if [[ "$args" == *"-X GET"* ]]; then
      if [[ -n "${FAKE_VIKUNJA_PROJECT_USERS_JSON:-}" ]]; then echo "$FAKE_VIKUNJA_PROJECT_USERS_JSON"; else echo '{"items":[{"username":"bot-hermes","permission":1}]}'; fi
    else
      echo '{"id":1,"username":"bot-hermes","permission":1}'
    fi
    exit "${FAKE_VIKUNJA_PROJECT_SHARE_EXIT:-0}" ;;
  *:3456/api/v2/projects*)
    [[ -n "${FAKE_CURL_FILE:-}" ]] && printf '%s\n' "$args" >> "${FAKE_CURL_FILE}"
    if [[ -n "${FAKE_VIKUNJA_PROJECTS_JSON:-}" ]]; then echo "$FAKE_VIKUNJA_PROJECTS_JSON"; else echo '{"items":[{"id":10,"title":"Inbox","max_permission":2}]}'; fi
    exit "${FAKE_VIKUNJA_PROJECTS_EXIT:-0}" ;;
  *:3456/api/v1/user*) echo "${FAKE_VIKUNJA_USER_JSON:-{\"id\":3,\"username\":\"bot-hermes\",\"email\":\"\",\"bot_owner_id\":1}}"; exit "${FAKE_VIKUNJA_USER_EXIT:-0}" ;;
  *:5678/healthz*) exit "${FAKE_N8N_HEALTH_EXIT:-0}" ;;
  *:5678/rest/owner/setup*) [[ -n "${FAKE_N8N_OWNER_MARKER:-}" ]] && : > "$FAKE_N8N_OWNER_MARKER"; echo '{"data":{"id":"owner"}}'; exit "${FAKE_N8N_OWNER_EXIT:-0}" ;;
  *:5678/rest/projects/personal" -o "*)
    [[ -n "${FAKE_CURL_FILE:-}" ]] && printf '%s\n' "$args" >> "${FAKE_CURL_FILE}"
    if [[ -n "${FAKE_N8N_PERSONAL_PROJECT_JSON:-}" ]]; then
      fake_n8n_response "$FAKE_N8N_PERSONAL_PROJECT_JSON" "${FAKE_N8N_PROJECTS_HTTP:-200}"
    else
      fake_n8n_response '{"data":{"id":"personal-project-id","name":"Personal","type":"personal"}}' "${FAKE_N8N_PROJECTS_HTTP:-200}"
    fi
    exit 0 ;;
  *:5678/rest/projects/*/folders/*" -o "*)
    [[ -n "${FAKE_CURL_FILE:-}" ]] && printf '%s\n' "$args" >> "${FAKE_CURL_FILE}"
    if [[ "$args" == *"-X POST"* ]]; then
      [[ -n "${FAKE_N8N_FOLDER_MARKER:-}" ]] && : > "$FAKE_N8N_FOLDER_MARKER"
      if [[ -n "${FAKE_N8N_FOLDER_CREATE_JSON:-}" ]]; then
        fake_n8n_response "$FAKE_N8N_FOLDER_CREATE_JSON" "${FAKE_N8N_FOLDER_CREATE_HTTP:-200}"
      else
        fake_n8n_response '{"data":{"id":"hermes-folder-id","name":"Hermes","parentFolderId":null}}' "${FAKE_N8N_FOLDER_CREATE_HTTP:-200}"
      fi
    elif [[ -n "${FAKE_N8N_FOLDERS_JSON:-}" ]]; then
      fake_n8n_response "$FAKE_N8N_FOLDERS_JSON" "${FAKE_N8N_FOLDERS_HTTP:-200}"
    elif [[ -n "${FAKE_N8N_FOLDER_MARKER:-}" && -e "${FAKE_N8N_FOLDER_MARKER}" ]]; then
      fake_n8n_response '{"count":1,"data":[{"id":"hermes-folder-id","name":"Hermes","parentFolderId":null}]}' "${FAKE_N8N_FOLDERS_HTTP:-200}"
    else
      fake_n8n_response '{"count":0,"data":[]}' "${FAKE_N8N_FOLDERS_HTTP:-200}"
    fi
    exit 0 ;;
  *:5678/rest/login*)
    if [[ -n "${FAKE_N8N_LOGIN_COUNT_FILE:-}" ]]; then
      login_count=0
      [[ -f "$FAKE_N8N_LOGIN_COUNT_FILE" ]] && login_count=$(cat "$FAKE_N8N_LOGIN_COUNT_FILE")
      login_count=$((login_count + 1))
      printf '%s\n' "$login_count" > "$FAKE_N8N_LOGIN_COUNT_FILE"
      if [[ ",${FAKE_N8N_LOGIN_FAIL_CALLS:-}," == *",$login_count,"* ]]; then
        exit 22
      fi
    fi
    if [[ "${FAKE_N8N_LOGIN_FORBID_EMAIL_FIELD:-0}" == "1" && "$args" == *'"email"'* ]]; then
      echo '{"code":"email_field_forbidden"}'
      exit 400
    fi
    if [[ "${FAKE_N8N_LOGIN_REQUIRE_EMAIL_OR_LDAP:-0}" == "1" && "$args" != *"emailOrLdapLoginId"* ]]; then
      echo '{"code":"invalid_type","path":["emailOrLdapLoginId"],"message":"Required"}'
      exit 400
    fi
    echo '{"data":{"id":"owner"}}'
    if [[ "${FAKE_N8N_LOGIN_AFTER_OWNER:-0}" == "1" && -n "${FAKE_N8N_OWNER_MARKER:-}" && -e "$FAKE_N8N_OWNER_MARKER" ]]; then
      exit 0
    fi
    exit "${FAKE_N8N_LOGIN_EXIT:-0}" ;;
  *:8642/health*) echo "${FAKE_HERMES_HEALTH:-{\"status\":\"ok\"}}"; exit "${FAKE_HERMES_LOCAL_API_EXIT:-0}" ;;
  *:8642/v1/models*) echo "${FAKE_HERMES_MODELS:-{\"data\":[{\"id\":\"hermes-agent\"}]}"; exit "${FAKE_HERMES_LOCAL_API_EXIT:-0}" ;;
  *:18789/*) exit "${FAKE_HERMES_DASHBOARD_EXIT:-0}" ;;
  *:8801/v1/models*) [[ "${FAKE_OCR_STATE:-healthy}" == healthy ]] && exit 0; exit 7 ;;
  */v1/chat/completions*)
    [[ "${FAKE_LITELLM_SMOKE_EXIT:-0}" == 0 ]] || exit "${FAKE_LITELLM_SMOKE_EXIT:-1}"
    if [[ -n "${FAKE_LITELLM_SMOKE_JSON:-}" ]]; then printf '%s\n' "$FAKE_LITELLM_SMOKE_JSON";
    else printf '%s\n' '{"choices":[{"message":{"content":"ok"}}],"usage":{"completion_tokens":1}}'; fi
    exit 0 ;;
  */model/info*) printf '%s\n' '{"data":[]}'; exit 0 ;;
  */v1/models*)
    if [[ "$args" == *":4000/v1/models"* && "$write_status" == 1 && ( "$stdin_payload" != *"Authorization: Bearer sk-"* || "$stdin_payload" == *"sk-invalid"* ) ]]; then printf 401; exit 0; fi
    ready="${FAKE_VLLM_READY:-1}"
    [[ "$args" != *":4000/v1/models"* ]] || ready="${FAKE_GATEWAY_READY:-1}"
    if [[ "$ready" == "1" ]]; then
      if [[ -n "${FAKE_LITELLM_MODELS:-}" ]]; then
        printf '%s\n' "$FAKE_LITELLM_MODELS"
      else
        if [[ -f "$HOME/.config/spark/litellm_config.yaml" ]]; then
          { sed -n 's/.*model_name: "\([^"]*\)".*/\1/p' "$HOME/.config/spark/litellm_config.yaml";
            sed -n 's/^  - {/{/p' "$HOME/.config/spark/litellm_config.yaml" | jq -r '.model_name';
          } | jq -Rn '{data:[inputs | {id:.}]}'
        else printf '%s\n' '{"data":[{"id":"main"},{"id":"vllm/Org/Alpha"}]}'; fi
      fi
      exit 0
    fi
    exit 7 ;;
  *)            [[ "${FAKE_OLLAMA_UP:-0}" == "1" ]] && exit 0; exit 7 ;;
esac
EOF
  chmod +x "${dir}/curl"

  cat > "${dir}/ss" <<'EOF'
#!/usr/bin/env bash
printf '%b' "${FAKE_SS_LISTEN:-LISTEN 0 4096 127.0.0.1:3456 0.0.0.0:*\nLISTEN 0 4096 127.0.0.1:5678 0.0.0.0:*\nLISTEN 0 4096 127.0.0.1:18789 0.0.0.0:*\nLISTEN 0 4096 127.0.0.1:4000 0.0.0.0:*\n}"
EOF
  chmod +x "${dir}/ss"

  cat > "${dir}/lsof" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
COMMAND   PID USER   FD   TYPE DEVICE SIZE/OFF NODE NAME
docker  1000 user   10u  IPv4 0t0 TCP 127.0.0.1:3456 (LISTEN)
docker  1000 user   11u  IPv4 0t0 TCP 127.0.0.1:5678 (LISTEN)
hermes  1001 user   12u  IPv4 0t0 TCP 127.0.0.1:18789 (LISTEN)
litellm 1002 user   13u  IPv4 0t0 TCP 127.0.0.1:4000 (LISTEN)
OUT
EOF
  chmod +x "${dir}/lsof"

  # systemctl mock for spark setup OS-hardening checks. list-unit-files echoes a unit only if we
  # pretend it's installed (a realistic control-plane subset); show -p returns the FAKE_* values,
  # applied to every unit (so FAKE_SSHD_OOMSCORE=-1000 marks them all protected).
  cat > "${dir}/systemctl" <<'EOF'
#!/usr/bin/env bash
args="$*"
case "$args" in
  *is-active*earlyoom*)        exit "${FAKE_EARLYOOM_ACTIVE:-1}" ;;
  *is-failed*systemd-sysctl*)  exit "${FAKE_SYSTEMD_SYSCTL_FAILED:-1}" ;;
  *list-unit-files*)
    for u in ssh.service dbus.service tailscaled.service systemd-logind.service systemd-resolved.service; do
      case "$args" in *"${u}"*) echo "${u} enabled enabled"; break ;; esac
    done ;;
  *"show -p MemoryMin"*)       echo "${FAKE_SSHD_MEMORYMIN:-}" ;;
  *"show -p OOMScoreAdjust"*)  echo "${FAKE_SSHD_OOMSCORE:-}" ;;
  *)                           exit 0 ;;
esac
EOF
  chmod +x "${dir}/systemctl"

  cat > "${dir}/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

read_value() {
  local env_name="$1" file_name="$2" fallback="$3" file_path=""
  file_path="${!file_name:-}"
  if [[ -n "$file_path" && -f "$file_path" ]]; then
    cat "$file_path"
  elif [[ -n "${!env_name:-}" ]]; then
    printf '%s\n' "${!env_name}"
  else
    printf '%s\n' "$fallback"
  fi
}

write_value() {
  local file_name="$1" value="$2" file_path=""
  file_path="${!file_name:-}"
  [[ -n "$file_path" ]] && printf '%s\n' "$value" > "$file_path"
  return 0
}

swap_total_mib() {
  local v
  v="$(read_value FAKE_SWAP_TOTAL_MIB FAKE_SWAP_TOTAL_MIB_FILE "")"
  if [[ -z "$v" ]]; then
    v="$(read_value FAKE_SWAP_TOTAL_GB FAKE_SWAP_TOTAL_GB_FILE 0)"
    v=$(( v * 1024 ))
  fi
  printf '%s\n' "$v"
}

swap_size_mib() {
  read_value FAKE_SWAPFILE_SIZE_MIB FAKE_SWAPFILE_SIZE_MIB_FILE 0
}

swap_used_mib() {
  local v
  v="$(read_value FAKE_SWAPFILE_USED_MIB FAKE_SWAPFILE_USED_MIB_FILE "")"
  if [[ -z "$v" ]]; then
    v="$(read_value FAKE_SWAP_USED_GB FAKE_SWAP_USED_GB_FILE 0)"
    v=$(( v * 1024 ))
  fi
  printf '%s\n' "$v"
}

swap_on() {
  read_value FAKE_SWAP_ON FAKE_SWAP_ON_FILE 0
}

record() {
  [[ -n "${FAKE_SUDO_LOG:-}" ]] && printf '%s\n' "$*" >> "$FAKE_SUDO_LOG"
}

args=("$@")
while [[ ${#args[@]} -gt 0 ]]; do
  case "${args[0]}" in
    -n|-S) args=("${args[@]:1}") ;;
    -p) args=("${args[@]:2}") ;;
    *) break ;;
  esac
done

if [[ "${args[0]:-}" == "true" ]]; then
  exit 0
fi

if [[ "${args[0]:-}" == "tee" ]]; then
  target="${args[1]:-}"
  content="$(cat)"
  record "tee ${target}: ${content}"
  if [[ "$target" == "/etc/sysctl.d/99-spark.conf" && "$content" =~ vm.swappiness=([0-9]+) ]]; then
    write_value FAKE_SWAPPINESS_FILE "${BASH_REMATCH[1]}"
  fi
  exit 0
fi

if [[ "${args[0]:-}" == "bash" && "${args[1]:-}" == "-c" ]]; then
  cmd="${args[2]:-}"
  record "$cmd"
  if [[ "$cmd" == install\ -o\ root\ -g\ root\ -m\ 0644\ --\ * ]]; then
    read -r -a install_args <<< "$cmd"
    source_path="${install_args[${#install_args[@]}-2]}"
    target="${install_args[${#install_args[@]}-1]}"
    content="$(cat "$source_path")"
    record "install ${target}: ${content}"
    if [[ "$target" == "/etc/sysctl.d/99-spark.conf" && "$content" =~ vm.swappiness=([0-9]+) ]]; then
      write_value FAKE_SWAPPINESS_FILE "${BASH_REMATCH[1]}"
    fi
  elif [[ "$cmd" == *"/swapfile.spark"* && "$cmd" == *"fallocate -l "* ]]; then
    desired="$(sed -n 's/.*fallocate -l \([0-9][0-9]*\)M .*/\1/p' <<<"$cmd")"
    total="$(swap_total_mib)"
    size="$(swap_size_mib)"
    on="$(swap_on)"
    base="$total"
    if [[ "$on" == "1" && "$size" -gt 0 ]]; then
      base=$(( total - size ))
      [[ "$base" -lt 0 ]] && base=0
    fi
    write_value FAKE_SWAPFILE_SIZE_MIB_FILE "$desired"
    write_value FAKE_SWAP_ON_FILE 1
    write_value FAKE_SWAPFILE_USED_MIB_FILE 0
    write_value FAKE_SWAP_TOTAL_MIB_FILE $(( base + desired ))
  elif [[ "$cmd" == *"swapon '/swapfile.spark'"* || "$cmd" == *"swapon /swapfile.spark"* ]]; then
    total="$(swap_total_mib)"
    size="$(swap_size_mib)"
    on="$(swap_on)"
    if [[ "$on" != "1" ]]; then
      write_value FAKE_SWAP_TOTAL_MIB_FILE $(( total + size ))
    fi
    write_value FAKE_SWAP_ON_FILE 1
  fi
  exit "${FAKE_SUDO_EXIT:-0}"
fi

record "${args[*]}"
exit "${FAKE_SUDO_EXIT:-0}"
EOF
  chmod +x "${dir}/sudo"

  cat > "${dir}/stat" <<'EOF'
#!/usr/bin/env bash
if [[ "${*: -1}" == "/swapfile.spark" && "$*" == *"-c%s"* || "${*: -1}" == "/swapfile.spark" && "$*" == *"-f%z"* ]]; then
  if [[ -n "${FAKE_SWAPFILE_SIZE_MIB_FILE:-}" && -f "$FAKE_SWAPFILE_SIZE_MIB_FILE" ]]; then
    mib=$(cat "$FAKE_SWAPFILE_SIZE_MIB_FILE")
  else
    mib="${FAKE_SWAPFILE_SIZE_MIB:-0}"
  fi
  [[ "$mib" -gt 0 ]] || exit 1
  printf '%s\n' $(( mib * 1048576 ))
  exit 0
fi
exec /usr/bin/stat "$@"
EOF
  chmod +x "${dir}/stat"

  # swapon mock: prints active swap devices. FAKE_SWAP_ON=1 → spark's swapfile present; default off.
  cat > "${dir}/swapon" <<'EOF'
#!/usr/bin/env bash
read_value() {
  local env_name="$1" file_name="$2" fallback="$3" file_path=""
  file_path="${!file_name:-}"
  if [[ -n "$file_path" && -f "$file_path" ]]; then
    cat "$file_path"
  elif [[ -n "${!env_name:-}" ]]; then
    printf '%s\n' "${!env_name}"
  else
    printf '%s\n' "$fallback"
  fi
}
on="$(read_value FAKE_SWAP_ON FAKE_SWAP_ON_FILE 0)"
total_mib="$(read_value FAKE_SWAP_TOTAL_MIB FAKE_SWAP_TOTAL_MIB_FILE "")"
if [[ -z "$total_mib" ]]; then
  total_gb="$(read_value FAKE_SWAP_TOTAL_GB FAKE_SWAP_TOTAL_GB_FILE 0)"
  total_mib=$(( total_gb * 1024 ))
fi
size_mib="$(read_value FAKE_SWAPFILE_SIZE_MIB FAKE_SWAPFILE_SIZE_MIB_FILE 0)"
used_mib="$(read_value FAKE_SWAPFILE_USED_MIB FAKE_SWAPFILE_USED_MIB_FILE "")"
if [[ -z "$used_mib" ]]; then
  used_gb="$(read_value FAKE_SWAP_USED_GB FAKE_SWAP_USED_GB_FILE 0)"
  used_mib=$(( used_gb * 1024 ))
fi
case "$*" in
  *"--show=SIZE"*|*"--show SIZE"*)
    if [[ "$total_mib" -gt 0 ]]; then
      printf '%s\n' $(( total_mib * 1048576 ))
    elif [[ "$on" == "1" && "$size_mib" -gt 0 ]]; then
      printf '%s\n' $(( size_mib * 1048576 ))
    fi
    ;;
  *"--show=NAME,USED"*|*"--show=NAME,USED --bytes"*)
    [[ "$on" == "1" ]] && printf '/swapfile.spark %s\n' $(( used_mib * 1048576 ))
    ;;
  *"--show=NAME"*)
    [[ "$on" == "1" ]] && echo "/swapfile.spark"
    ;;
esac
exit 0
EOF
  chmod +x "${dir}/swapon"

  # free mock: supports free -g and free -m. Swap total default 0 (off).
  cat > "${dir}/free" <<'EOF'
#!/usr/bin/env bash
read_value() {
  local env_name="$1" file_name="$2" fallback="$3" file_path=""
  file_path="${!file_name:-}"
  if [[ -n "$file_path" && -f "$file_path" ]]; then
    cat "$file_path"
  elif [[ -n "${!env_name:-}" ]]; then
    printf '%s\n' "${!env_name}"
  else
    printf '%s\n' "$fallback"
  fi
}
st_mib="$(read_value FAKE_SWAP_TOTAL_MIB FAKE_SWAP_TOTAL_MIB_FILE "")"
if [[ -z "$st_mib" ]]; then
  st_gb="$(read_value FAKE_SWAP_TOTAL_GB FAKE_SWAP_TOTAL_GB_FILE 0)"
  st_mib=$(( st_gb * 1024 ))
fi
su_mib="$(read_value FAKE_SWAP_USED_MIB FAKE_SWAP_USED_MIB_FILE "")"
if [[ -z "$su_mib" ]]; then
  su_gb="$(read_value FAKE_SWAP_USED_GB FAKE_SWAP_USED_GB_FILE 0)"
  su_mib=$(( su_gb * 1024 ))
fi
if [[ "$*" == *"-m"* ]]; then
  div=1
else
  div=1024
fi
st=$(( st_mib / div )); su=$(( su_mib / div ))
rt="${FAKE_RAM_TOTAL_GB:-121}"; ru="${FAKE_RAM_USED_GB:-40}"; rf="${FAKE_RAM_FREE_GB:-50}"; ra="${FAKE_RAM_AVAIL_GB:-114}"
if [[ "$div" -eq 1 ]]; then
  rt=$(( rt * 1024 )); ru=$(( ru * 1024 )); rf=$(( rf * 1024 )); ra=$(( ra * 1024 ))
fi
printf '               total        used        free      shared  buff/cache   available\n'
printf 'Mem:    %11d %11d %11d %11d %11d %11d\n' "$rt" "$ru" "$rf" 0 28 "$ra"
printf 'Swap:   %11d %11d %11d\n' "$st" "$su" "$(( st - su ))"
EOF
  chmod +x "${dir}/free"

  # sysctl mock: report vm.swappiness from FAKE_SWAPPINESS (empty = unset).
  cat > "${dir}/sysctl" <<'EOF'
#!/usr/bin/env bash
read_swappiness() {
  if [[ -n "${FAKE_SWAPPINESS_FILE:-}" && -f "$FAKE_SWAPPINESS_FILE" ]]; then
    cat "$FAKE_SWAPPINESS_FILE"
  else
    printf '%s\n' "${FAKE_SWAPPINESS:-}"
  fi
}
case "$*" in
  *vm.swappiness*) read_swappiness ;;
esac
exit 0
EOF
  chmod +x "${dir}/sysctl"

  cat > "${dir}/tailscale" <<'EOF'
#!/usr/bin/env bash
[[ -n "${FAKE_TAILSCALE_FILE:-}" ]] && printf '%s\n' "$*" >> "${FAKE_TAILSCALE_FILE}"
case "${1:-}" in
  ip)
    [[ "${2:-}" == "-4" ]] && echo "${FAKE_TAILSCALE_IP:-100.64.0.10}" ;;
  version)
    if [[ -n "${FAKE_TAILSCALE_UPDATE_MARKER:-}" && -e "$FAKE_TAILSCALE_UPDATE_MARKER" ]]; then
      echo "${FAKE_TAILSCALE_VERSION_AFTER_UPDATE:-1.96.5}"
    else
      echo "${FAKE_TAILSCALE_VERSION:-1.96.5}"
    fi ;;
  update)
    [[ -n "${FAKE_TAILSCALE_UPDATE_MARKER:-}" ]] && : > "$FAKE_TAILSCALE_UPDATE_MARKER"
    exit "${FAKE_TAILSCALE_UPDATE_EXIT:-0}" ;;
  status)
    if [[ "${2:-}" == "--json" ]]; then
      if [[ -n "${FAKE_TAILSCALE_STATUS_JSON_FILE:-}" && -f "$FAKE_TAILSCALE_STATUS_JSON_FILE" ]]; then
        status=$(cat "$FAKE_TAILSCALE_STATUS_JSON_FILE")
      elif [[ -n "${FAKE_TAILSCALE_STATUS_JSON:-}" ]]; then
        status="$FAKE_TAILSCALE_STATUS_JSON"
      else
        status='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"Tags":["tag:spark"]}}'
      fi
      if [[ -f "$HOME/.config/spark/workspace/dsh/state/test-serve" ]]; then
        jq -c '
          .Self.CapMap //= (["tasks","vikunja","n8n","hermes"] |
            map({key:("services/"+.),value:[{Name:("svc:"+.),Ports:["tcp:443"]}]}) | from_entries) |
          .Self.CapMap["service-host"] += [{"svc:dsh":["100.78.237.114"]}]
        ' <<<"$status"
      else
        printf '%s\n' "$status"
      fi
      exit 0
    fi
    exit "${FAKE_TAILSCALE_STATUS_EXIT:-1}" ;;
  serve)
    dsh_serve="$HOME/.config/spark/workspace/dsh/state/test-serve"
    if [[ "${2:-}" == "get-config" && "${3:-}" == "--all" ]]; then
      if [[ -f "$dsh_serve" ]]; then
        config=${FAKE_TAILSCALE_SERVE_CONFIG:-'{"services":{"svc:tasks":{"endpoints":{"tcp:443":"http://127.0.0.1:3456"}},"svc:n8n":{"endpoints":{"tcp:443":"http://127.0.0.1:5678"}},"svc:hermes":{"endpoints":{"tcp:443":"http://127.0.0.1:18790"}}}}'}
        printf '%s\n' "$config" | jq -c --arg target "$(cat "$dsh_serve")" \
          '.services["svc:dsh"].endpoints["tcp:443"]=$target' 2>/dev/null ||
          printf '%s\n' "$config"
      else
        echo "${FAKE_TAILSCALE_SERVE_CONFIG:-svc:tasks 127.0.0.1:3456\nsvc:n8n 127.0.0.1:5678\nsvc:hermes 127.0.0.1:18790}"
      fi
      exit "${FAKE_TAILSCALE_GET_CONFIG_EXIT:-0}"
    fi
    if [[ "$*" == *"--service=svc:dsh"* && "${FAKE_TAILSCALE_SERVE_EXIT:-0}" == 0 ]]; then
      if [[ -n "${FAKE_DSH_SERVICE_LOG:-}" && "${*: -1}" != off ]]; then
        [[ -e "${FAKE_DSH_SERVICE_LOG}.registered" ]] || exit 1
        printf 'advertise\n' >> "$FAKE_DSH_SERVICE_LOG"
      fi
      if [[ "${*: -1}" == off ]]; then rm -f "$dsh_serve"; else printf '%s\n' "${*: -1}" >"$dsh_serve"; fi
    fi
    [[ "${2:-}" == "status" ]] && exit 0
    [[ -n "${FAKE_TAILSCALE_SERVE_STDERR:-}" ]] && printf '%s\n' "${FAKE_TAILSCALE_SERVE_STDERR}" >&2
    exit "${FAKE_TAILSCALE_SERVE_EXIT:-0}" ;;
  funnel)
    if [[ "${2:-}" == "reset" ]]; then
      [[ -n "${FAKE_TAILSCALE_FUNNEL_RESET_MARKER:-}" ]] && : > "$FAKE_TAILSCALE_FUNNEL_RESET_MARKER"
      exit "${FAKE_TAILSCALE_FUNNEL_RESET_EXIT:-0}"
    fi
    if [[ "${2:-}" == "status" ]]; then
      if [[ -n "${FAKE_TAILSCALE_FUNNEL_RESET_MARKER:-}" && -e "$FAKE_TAILSCALE_FUNNEL_RESET_MARKER" ]]; then
        printf '%b' "${FAKE_TAILSCALE_FUNNEL_AFTER_RESET_STATUS:-}"
        exit "${FAKE_TAILSCALE_FUNNEL_AFTER_RESET_EXIT:-1}"
      fi
      printf '%b' "${FAKE_TAILSCALE_FUNNEL_STATUS:-}"
      exit "${FAKE_TAILSCALE_FUNNEL_EXIT:-1}"
    fi
    exit 1 ;;
  *)
    exit 0 ;;
esac
EOF
  chmod +x "${dir}/tailscale"

  cat > "${dir}/nemohermes" <<'EOF'
#!/usr/bin/env bash
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf '%s\n' "$*" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'NEMOCLAW_AGENT=%s\n' "${NEMOCLAW_AGENT:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'NEMOCLAW_PREFERRED_API=%s\n' "${NEMOCLAW_PREFERRED_API:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'NEMOCLAW_ENDPOINT_URL=%s\n' "${NEMOCLAW_ENDPOINT_URL:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'NEMOCLAW_MODEL=%s\n' "${NEMOCLAW_MODEL:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'COMPATIBLE_API_KEY=%s\n' "${COMPATIBLE_API_KEY:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'NEMOCLAW_LOCAL_INFERENCE_TIMEOUT=%s\n' "${NEMOCLAW_LOCAL_INFERENCE_TIMEOUT:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'NEMOCLAW_SANDBOX_READY_TIMEOUT=%s\n' "${NEMOCLAW_SANDBOX_READY_TIMEOUT:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'NEMOCLAW_NO_GPU=%s\n' "${NEMOCLAW_NO_GPU:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'NEMOCLAW_SANDBOX_GPU=%s\n' "${NEMOCLAW_SANDBOX_GPU:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'CHAT_UI_URL=%s\n' "${CHAT_UI_URL:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'NEMOCLAW_HERMES_DASHBOARD_HOST=%s\n' "${NEMOCLAW_HERMES_DASHBOARD_HOST:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'NEMOCLAW_CONFIRM_LEGACY_MANAGED_RECREATE=%s\n' "${NEMOCLAW_CONFIRM_LEGACY_MANAGED_RECREATE:-}" >> "${FAKE_NEMOHERMES_FILE}"
[[ -n "${FAKE_NEMOHERMES_FILE:-}" ]] && printf 'TMPDIR=%s\n' "${TMPDIR:-}" >> "${FAKE_NEMOHERMES_FILE}"
if [[ "${FAKE_HERMES_STRICT_CONFIG:-0}" == "1" && "$*" == *"hermes exec"* && "$*" == *"hermes config"* ]]; then
  case "$*" in
    *"--key"*|*"--value"*|*"--format"*|*"--config-accept-new-path"*) exit 64 ;;
  esac
fi
case "$*" in
  *"update --check"*)
    if [[ -n "${FAKE_NEMOHERMES_UPDATE_MARKER:-}" && -e "$FAKE_NEMOHERMES_UPDATE_MARKER" ]]; then
      echo "${FAKE_NEMOHERMES_UPDATE_AFTER_CHECK:-Current NemoHermes version: 0.0.78
Latest maintained version: 0.0.78
Update available:         no}"
    else
      echo "${FAKE_NEMOHERMES_UPDATE_CHECK:-Current NemoHermes version: 0.0.55
Latest maintained version: 0.0.78
Update available:         no}"
    fi
    exit "${FAKE_NEMOHERMES_UPDATE_CHECK_EXIT:-0}" ;;
  --version) echo "${FAKE_NEMOHERMES_VERSION:-}" ;;
  *"update --yes"*)
    [[ -n "${FAKE_NEMOHERMES_UPDATE_MARKER:-}" ]] && : > "$FAKE_NEMOHERMES_UPDATE_MARKER"
    exit "${FAKE_NEMOHERMES_UPDATE_EXIT:-0}" ;;
  *dashboard-url*) echo "${FAKE_NEMOHERMES_DASHBOARD_URL:-http://127.0.0.1:18789}" ;;
  *"inference get --json"*) echo "${FAKE_NEMOHERMES_INFERENCE_JSON:-{\"provider\":\"compatible-endpoint\",\"model\":\"main\"}}" ;;
  *"inference get"*) echo "${FAKE_NEMOHERMES_INFERENCE_TEXT:-Provider: compatible-endpoint Model: main}" ;;
  *"hermes config get --key model.default --format json"*) printf '"%s"\n' "${FAKE_HERMES_CONFIG_MODEL:-main}" ;;
  *"hermes config get --key _nemoclaw_upstream.model --format json"*) printf '"%s"\n' "${FAKE_HERMES_CONFIG_UPSTREAM_MODEL:-${FAKE_HERMES_CONFIG_MODEL:-main}}" ;;
  *"hermes config get --key web.backend --format json"*) printf '"%s"\n' "${FAKE_HERMES_WEB_CONFIG_BACKEND:-ddgs}" ;;
  *"hermes config get --key web.search_backend --format json"*) printf '"%s"\n' "${FAKE_HERMES_WEB_CONFIG_SEARCH:-ddgs}" ;;
  *"hermes config get --format json"*)
    if [[ -n "${FAKE_HERMES_CONFIG_JSON:-}" ]]; then
      printf '%s\n' "$FAKE_HERMES_CONFIG_JSON"
    else
      printf '%s\n' '{"platform_toolsets":{"cli":["audio","browser","nemoclaw"]}}'
    fi ;;
  *"policy-explain --json"*) echo "${FAKE_NEMOHERMES_POLICY_JSON:-{\"tier\":\"restricted\",\"appliedPresets\":[]}}" ;;
  *"policy-explain"*) echo "${FAKE_NEMOHERMES_POLICY_TEXT:-Policy tier: restricted}" ;;
  *"policy-list"*) echo "${FAKE_NEMOHERMES_POLICY_LIST:-restricted}" ;;
  *"hermes exec"*"hermes tools list --platform cli"*)
    printf '%b\n' "${FAKE_HERMES_TOOLS_LIST:-Built-in toolsets (cli):
  enabled  terminal
  enabled  file
  enabled  web
  enabled  skills
  enabled  memory
  enabled  todo
  enabled  cronjob
  enabled  delegation
  disabled  browser
  disabled  code_execution
  disabled  vision
  disabled  video
  disabled  image_gen
  disabled  video_gen
  disabled  x_search
  disabled  tts
  disabled  context_engine
  disabled  session_search
  disabled  clarify
  disabled  homeassistant
  disabled  spotify
  disabled  yuanbao
  disabled  computer_use}" ;;
  *"hermes exec"*"sh -lc"*"command -v python3"*) echo "${FAKE_HERMES_PYTHON_BINARY:-/opt/hermes/.venv/bin/python3}" ;;
  *"hermes exec"*"uv pip install"*"--target"*"ddgs"*)
    [[ -n "${FAKE_HERMES_DDGS_INSTALL_MARKER:-}" ]] && : > "$FAKE_HERMES_DDGS_INSTALL_MARKER"
    exit "${FAKE_HERMES_DDGS_INSTALL_EXIT:-0}" ;;
  *"hermes exec"*"import ddgs"*)
    [[ -n "${FAKE_HERMES_DDGS_INSTALL_MARKER:-}" && -e "$FAKE_HERMES_DDGS_INSTALL_MARKER" ]] && exit 0
    exit "${FAKE_HERMES_DDGS_IMPORT_EXIT:-0}" ;;
  *"hermes exec"*"backend=\"duckduckgo\""*) exit "${FAKE_HERMES_DDGS_SEARCH_EXIT:-0}" ;;
  *"hermes exec"*"spark-doctor-delete-probe"*) exit "${FAKE_HERMES_SESSION_DELETE_EXIT:-0}" ;;
  *"hermes exec"*"hermes plugins list --plain --no-bundled"*)
    printf '%b\n' "${FAKE_HERMES_PLUGINS_LIST:-enabled user 1.0.0 web-spark-ddgs}" ;;
  *"hermes exec"*"hermes config get web.backend --json"*) printf '"%s"\n' "${FAKE_HERMES_WEB_CONFIG_BACKEND:-ddgs}" ;;
  *"hermes exec"*"hermes config get web.search_backend --json"*) printf '"%s"\n' "${FAKE_HERMES_WEB_CONFIG_SEARCH:-ddgs}" ;;
  *"channels status --channel whatsapp --json"*) echo "${FAKE_WHATSAPP_STATUS_JSON:-{\"verdict\":\"healthy\"}}" ;;
  *"hermes exec"*"-X POST"*"/labels"*)
    [[ "${FAKE_HERMES_TODOIST_LABEL_CREATE_EXIT:-0}" == "0" ]] || exit "${FAKE_HERMES_TODOIST_LABEL_CREATE_EXIT}"
    [[ -n "${FAKE_HERMES_TODOIST_LABEL_STATE_FILE:-}" ]] && : > "$FAKE_HERMES_TODOIST_LABEL_STATE_FILE"
    echo '{"id":"label-hermes","name":"Hermes"}'
    exit 0 ;;
  *"hermes exec"*"/labels?limit=200"*)
    if [[ -n "${FAKE_HERMES_TODOIST_LABELS_JSON:-}" ]]; then
      printf '%s\n' "$FAKE_HERMES_TODOIST_LABELS_JSON"
    elif [[ -n "${FAKE_HERMES_TODOIST_LABEL_STATE_FILE:-}" && ! -e "$FAKE_HERMES_TODOIST_LABEL_STATE_FILE" ]]; then
      echo '{"results":[],"next_cursor":null}'
      exit 1
    else
      echo '{"results":[{"id":"label-hermes","name":"Hermes"}],"next_cursor":null}'
    fi
    exit "${FAKE_HERMES_TODOIST_API_EXIT:-0}" ;;
  *"hermes exec"*"/projects?limit=1"*)
    echo "${FAKE_HERMES_TODOIST_PROJECTS_JSON:-{\"results\":[]}}"
    exit "${FAKE_HERMES_TODOIST_API_EXIT:-0}" ;;
  *"hermes exec"*"/user"*)
    echo "${FAKE_HERMES_VIKUNJA_USER_JSON:-{\"id\":3,\"username\":\"bot-hermes\",\"bot_owner_id\":1}}"
    exit "${FAKE_HERMES_VIKUNJA_API_EXIT:-0}" ;;
  *doctor*) exit "${FAKE_NEMOHERMES_DOCTOR_EXIT:-0}" ;;
  *status*) echo "${FAKE_NEMOHERMES_STATUS:-Hermes ready}" ;;
  *logs*) echo "Hermes logs" ;;
esac
exit "${FAKE_NEMOHERMES_EXIT:-0}"
EOF
  chmod +x "${dir}/nemohermes"

  cat > "${dir}/openshell" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
args="$*"
policy_state="${FAKE_OPENSHELL_POLICY_BODY_FILE:-${HOME:-/tmp}/.fake-openshell-policy.json}"
[[ -n "${FAKE_OPENSHELL_FILE:-}" ]] && printf '%s\n' "$args" >> "$FAKE_OPENSHELL_FILE"
case "$args" in
  "settings get --global --json")
    printf '{"settings":{"providers_v2_enabled":"%s"}}\n' "${FAKE_OPENSHELL_PROVIDERS_V2:-true}" ;;
  "settings set --global --key providers_v2_enabled --value true --yes")
    exit "${FAKE_OPENSHELL_SETTINGS_EXIT:-0}" ;;
  "provider list -o json")
    if [[ "${FAKE_OPENSHELL_PROVIDER_EXISTS:-1}" == "1" ]]; then
      printf '[{"name":"spark-vikunja","type":"spark-vikunja-v1","credential_keys":["VIKUNJA_API_TOKEN"]}]\n'
    else
      printf '[]\n'
    fi ;;
  provider\ profile\ export*)
    [[ "${FAKE_OPENSHELL_PROVIDER_EXISTS:-1}" == "1" ]] ;;
  provider\ create*|provider\ update*)
    exit "${FAKE_OPENSHELL_PROVIDER_EXIT:-0}" ;;
  "sandbox provider list hermes")
    if [[ "${FAKE_OPENSHELL_PROVIDER_ATTACHED:-1}" == "1" ]]; then
      printf 'spark-vikunja  generic  1  0\n'
    fi ;;
  "policy get hermes --base -o json")
    if [[ -s "$policy_state" ]]; then
      printf '{"policy":'
      cat "$policy_state"
      printf '}\n'
    else
      printf '%s\n' "${FAKE_OPENSHELL_BASE_POLICY_JSON:-{\"policy\":{\"version\":1,\"filesystem_policy\":{\"include_workdir\":true,\"read_only\":[\"/usr\"],\"read_write\":[\"/sandbox\",\"/tmp\"]},\"process\":{\"run_as_user\":\"sandbox\",\"run_as_group\":\"sandbox\"},\"network_policies\":{}}}}"
    fi ;;
  policy\ set\ hermes\ --policy*)
    policy_file=""
    previous=""
    for arg in "$@"; do
      [[ "$previous" == "--policy" ]] && policy_file="$arg"
      previous="$arg"
    done
    if [[ -n "$policy_file" ]]; then
      mkdir -p "$(dirname "$policy_state")"
      cp "$policy_file" "$policy_state"
    fi
    exit "${FAKE_OPENSHELL_POLICY_EXIT:-0}" ;;
  sandbox\ provider\ attach*|policy\ update*)
    exit "${FAKE_OPENSHELL_POLICY_EXIT:-0}" ;;
  "forward list")
    if [[ "${FAKE_OPENSHELL_FORWARDS_READY:-1}" == "1" ]]; then
      printf 'SANDBOX BIND PORT PID STATUS\n'
      printf 'hermes 127.0.0.1 18789 100 running\n'
      printf 'hermes 127.0.0.1 8642 101 running\n'
    fi ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "${dir}/openshell"

  # ssh mock for spark setup remote tests. Opening the ControlMaster (-fN) and closing it
  # (-O exit) succeed; otherwise the last arg is the remote command and we answer probes.
  # FAKE_SSH_NVIDIA=1 makes the fake remote look like an NVIDIA/vLLM box.
  # FAKE_SSH_HOME runs the remote command for real, with that directory as the remote HOME.
  cat > "${dir}/ssh" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  [[ "$a" == "-fN" || "$a" == "-O" ]] && exit 0
done
cmd="${@: -1}"
if [[ "$cmd" == "bash -s" ]]; then
  cmd=$(cat)
  [[ -n "${FAKE_SSH_SCRIPT_FILE:-}" ]] && printf '%s\n' "$cmd" >> "$FAKE_SSH_SCRIPT_FILE"
fi
if [[ -n "${FAKE_SSH_HOME:-}" ]]; then HOME="$FAKE_SSH_HOME" exec bash -c "$cmd"; fi
case "$cmd" in
  *"uname -s"*)            echo Linux ;;
  *"uname -m"*)            echo aarch64 ;;
  *"nvidia-smi -L"*)       [[ "${FAKE_SSH_NVIDIA:-0}" == "1" ]] && exit 0 || exit 1 ;;
  *"query-gpu"*)           echo "Remote GPU" ;;
  *"mkdir -p ~/.local/bin"*) exit 0 ;;
  *"cat > ~/.local/bin/spark"*) exit 0 ;;
  *"mkdir -p ~/.local/share/spark/scripts"*) exit 0 ;;
  *"cat > ~/.local/share/spark/scripts/hf_model_inspect.py"*) exit 0 ;;
  *"hf-inspect-venv/bin/python -c"*) exit 0 ;;
  *'grep -q "local/bin"'*) exit 0 ;;
  *"command -v ollama"*)   exit 1 ;;
  *"command -v systemctl"*) exit 0 ;;
  *is-active*earlyoom*)    exit 1 ;;
  *"list-unit-files"*)     echo "ssh.service enabled enabled" ;;
  *"show -p MemoryMin"*)   echo "" ;;
  *'grep -m1 "^VERSION="'*) echo "${FAKE_REMOTE_SPARK_VERSION:-0.0.0}" ;;
  *"export SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo"*\
*"export SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com"*\
*"export SPARK_WORKSPACE_N8N_EMAIL=m@example.com"*\
*"export PATH=\$HOME/.local/bin:\$HOME/.cargo/bin:\$PATH; spark ws setup --yes --model Org/Alpha --tailscale-mode ports --task-manager vikunja --postgres-image postgres:18.1 --vikunja-image vikunja/vikunja:1.2.3 --n8n-image docker.n8n.io/n8nio/n8n:1.100.0"*) echo "remote workspace with creds ok" ;;
  *"export PATH=\$HOME/.local/bin:\$HOME/.cargo/bin:\$PATH; spark ws setup --check --model Org/Alpha --tailscale-mode ports --task-manager vikunja --postgres-image postgres:18.1 --vikunja-image vikunja/vikunja:1.2.3 --n8n-image docker.n8n.io/n8nio/n8n:1.100.0"*) echo "remote workspace with opts ok" ;;
  *"export PATH=\$HOME/.local/bin:\$HOME/.cargo/bin:\$PATH; spark ws setup --check --model Org/Alpha --task-manager vikunja"*) echo "remote workspace ok" ;;
  *"export PATH=\$HOME/.local/bin:\$HOME/.cargo/bin:\$PATH; spark ws doctor --strict --model Org/Alpha"*) echo "remote strict doctor ok" ;;
  *"export PATH=\$HOME/.local/bin:\$HOME/.cargo/bin:\$PATH; spark ws doctor --model Org/Alpha"*) echo "remote doctor ok" ;;
  *)                       exit 1 ;;
esac
exit 0
EOF
  chmod +x "${dir}/ssh"

  # hf mock: "downloads" by writing files into the HF cache. config.json carries known
  # KV dims; the index reports ~14 GB of weights (total_size).
  cat > "${dir}/hf" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == "download" ]] || exit 0
[[ -z "${FAKE_HF_ARGS_FILE:-}" ]] || printf '%s\n' "$*" >> "$FAKE_HF_ARGS_FILE"
repo="$2"; shift 2
file=""; revision=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --revision) revision="$2"; shift 2 ;;
    *) file="$1"; shift ;;
  esac
done
dir="${HOME}/.cache/huggingface/hub/models--${repo//\//--}/snapshots/${revision}"
mkdir -p "$dir"
case "$file" in
  config.json)
    cat > "${dir}/config.json" <<JSON
{ "model_type":"qwen3","architectures":["Qwen3ForCausalLM"],"num_hidden_layers":48,
  "num_key_value_heads":4,"num_attention_heads":32,"head_dim":128,"hidden_size":2048,
  "max_position_embeddings":262144,"quantization_config":{"quant_method":"nvfp4"} }
JSON
    ;;
  model.safetensors.index.json)
    echo '{ "metadata": { "total_size": 15032385536 } }' > "${dir}/model.safetensors.index.json"
    ;;
  "")
    : > "${dir}/model-00001-of-00001.safetensors"
    ;;
esac
EOF
  chmod +x "${dir}/hf"
}

test_suite_includes() {
  local test_id="$1"
  [[ "$test_suite" == "all" ]] && return 0

  case "$test_id" in
    test_architecture_command_maps_core_boundaries|\
    test_single_file_build_matches_modules|\
    test_source_guard_loads_without_dispatch|\
    test_alias_create_preserves_dash_prefixed_args|\
    test_alias_list_renders_aligned_sorted_table|\
    test_alias_remove_accepts_multiple_names|\
    test_numeric_output_ignores_comma_decimal_locale|\
    test_alias_capture_replays_image_env_and_operational_overrides|\
    test_alias_capture_rejects_secret_flags|\
    test_alias_capture_refuses_unhealthy_run|\
    test_startup_crash_loop_fails_fast|\
    test_startup_timeout_exits_nonzero|\
    test_startup_success_and_no_wait_exit_zero|\
    test_alias_backend_mismatch_fails_closed|\
    test_bundle_catalog_embeds_and_validates_builtin|\
    test_bundle_revision_hash_tracks_permissions|\
    test_bundle_archive_preserves_metadata|\
    test_bundle_pin_reuses_image_without_build|\
    test_bundle_remove_accepts_multiple_names|\
    test_bundle_validation_requires_declared_applied_patches|\
    test_bundle_sync_checks_git_catalog|\
    test_bundle_submit_dry_run_prepares_new_and_updated_changes|\
    test_bundle_submit_opens_confirmed_draft_pr|\
    test_bundle_submit_uses_fork_without_write_permission|\
    test_bundle_imports_external_folder_and_run_builds_with_docker_cache|\
    test_bundle_run_resolves_defaults_and_dynamic_options|\
    test_bundle_startup_retries_use_effective_arguments|\
    test_bundle_capture_uses_live_arguments_after_adjustment|\
    test_alias_create_from_bundle_stores_bundle_and_adjustments|\
    test_total_mem_detection_positive|\
    test_port_auto_skips_busy|\
    test_config_set_and_show|\
    test_pull_ollama_routes|\
    test_status_ollama_lists|\
    test_stop_ollama_unloads|\
    test_detect_metal_on_apple_silicon|\
    test_detect_cpu_without_gpu|\
    test_gateway_ollama_route_mac|\
    test_setup_picker_routes_to_host|\
    test_help_text_tracks_current_cli|\
    test_workspace_help_and_command|\
    test_workspace_dashboard_proxy_rewrites_host_on_loopback|\
    test_workspace_status_json_quiet_and_containers|\
    test_workspace_backup_manifest_and_verify|\
    test_workspace_backup_verify_flags_public_backup_file)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

run_test() {
  local name="$1" test_id="${2:-}" test_number
  shift

  discovered=$((discovered + 1))
  test_suite_includes "$test_id" || return 0
  # shellcheck disable=SC2053 # A glob intentionally selects test functions.
  [[ -z "${SPARK_TEST_FILTER:-}" || "$test_id" == ${SPARK_TEST_FILTER} ]] || return 0
  eligible=$((eligible + 1))
  test_number=$((eligible - 1))
  (( test_number % test_shard_total == test_shard_index )) || return 0
  selected=$((selected + 1))

  if [[ "$test_list_only" == "1" ]]; then
    printf "%s\n" "$test_id"
    return 0
  fi

  if "$@"; then
    printf "ok - %s\n" "$name"
    passed=$((passed + 1))
  else
    printf "not ok - %s\n" "$name"
    failed=$((failed + 1))
  fi
}

test_architecture_command_maps_core_boundaries() {
  local tmp output
  tmp=$(mktemp -d)
  output=$(HOME="${tmp}/home" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified "$SPARK" architecture 2>&1)
  rm -rf "$tmp"

  [[ "$output" == *"Packaging invariant:"* ]] &&
    [[ "$output" == *"Runtime domains:"* ]] &&
    [[ "$output" == *"src/commands/*.sh"* ]] &&
    [[ "$output" == *"workspace"* ]] &&
    [[ "$output" == *"gateway"* ]] &&
    [[ "$output" == *".github/workflows/ci.yml"* ]]
}

test_benchmark_auto_selects_single_model() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_OS_OVERRIDE=Linux \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8007\t1.0\t1.0\t0.0\n' \
    "$SPARK" benchmark --dry-run 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Benchmark target: Org/Alpha (spark-vllm-alpha, port 8007)"* ]] &&
    [[ "$out" == *'"source":"garage-bAInd/Open-Platypus"'* ]] &&
    [[ "$out" == *'"split":"train"'* ]] &&
    [[ "$out" == *"kind=sweep,sweep_size=5"* ]] &&
    [[ "$out" == *"ghcr.io/vllm-project/guidellm:v0.7.2"* ]] &&
    [[ "$out" == *"--network host"* ]]
}

test_mem_util_accepts_leading_decimal_point() {
  local tmp
  tmp=$(mktemp -d)
  HOME="$tmp" SPARK_BACKEND=vllm bash -c '
    source "$1"
    is_mem_util .70
    is_mem_util 0.70
    ! is_mem_util 1.01
  ' _ "$SPARK"
  rm -rf "$tmp"
}

test_benchmark_requires_model_when_noninteractive() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1\t1\t0\nspark-vllm-beta\tOrg/Beta\t8001\t1\t1\t0\n' \
    "$SPARK" benchmark --dry-run 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] && [[ "$out" == *"Several models are running; choose one with --model"* ]]
}

test_benchmark_interactively_selects_model() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(printf '2\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_ASSUME_INTERACTIVE=1 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1\t1\t0\nspark-vllm-beta\tOrg/Beta\t8001\t1\t1\t0\n' \
    "$SPARK" benchmark --dry-run 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"1) Org/Alpha"* ]] && [[ "$out" == *"2) Org/Beta"* ]] &&
    [[ "$out" == *"Benchmark target: Org/Beta (spark-vllm-beta, port 8001)"* ]]
}

test_benchmark_runs_guidellm_and_writes_manifest() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out calls manifest
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_OS_OVERRIDE=Linux \
    FAKE_DOCKER_ARGS_FILE="${tmp}/docker.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1\t1\t0\n' \
    "$SPARK" benchmark --model Org/Alpha --profile synchronous --duration 12 \
      --thinking on --output-dir "${tmp}/results" -- --disable-console-interactive >/dev/null 2>&1
  calls=$(cat "${tmp}/docker.log" 2>/dev/null || true)
  manifest="${tmp}/results/spark.json"
  out=$(jq -r '[.model,.profile,.constraint,.thinking,(.seed|tostring)] | join("|")' "$manifest" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$calls" == *"ghcr.io/vllm-project/guidellm:v0.7.2 run"* ]] &&
    [[ "$calls" == *"--disable-console-interactive"* ]] &&
    [[ "$calls" == *"chat_template_kwargs"* ]] &&
    [[ "$out" == "Org/Alpha|kind=synchronous|kind=max_duration,seconds=12|on|42" ]]
}

test_single_file_build_matches_modules() {
  "${ROOT_DIR}/scripts/build-single-file.sh" --check
}

test_source_guard_loads_without_dispatch() {
  local tmp output status
  tmp=$(mktemp -d)
  output=$(HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=x86_64 SPARK_ACCEL=cpu SPARK_BACKEND=ollama bash -c '
    script="$1"
    set -- unknown
    source "$script"
    declare -F main >/dev/null
    declare -F cmd_architecture >/dev/null
    printf "loaded:%s:%s\n" "$VERSION" "$BACKEND"
  ' _ "$SPARK" 2>&1)
  status=$?
  rm -rf "$tmp"

  [[ "$status" -eq 0 ]] && [[ "$output" == loaded:*:ollama ]]
}

test_super_productivity_workspace_files() {
  local tmp compose env sync_env dockerfile supersync_dockerfile supersync_patch headless_patch gateway_absent mode init_mode
  tmp=$(mktemp -d)
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_WORKSPACE_TASK_MANAGER=super-productivity \
    SPARK_WORKSPACE_TAILSCALE_MODE=services bash -c '
      source "$1"
      mkdir -p "$WORKSPACE_CONFIG_DIR"
      workspace_install_file "$WORKSPACE_ENV_FILE" 600 <<EOF
WORKSPACE_SUPERSYNC_IMAGE=spark/supersync:18.7.0
WORKSPACE_SUPER_PRODUCTIVITY_ELECTRON_IMAGE=spark/super-productivity-electron:18.7.0
WORKSPACE_SUPER_PRODUCTIVITY_VERSION=v18.7.0
WORKSPACE_SUPER_PRODUCTIVITY_COMMIT=4212ed4b0d95b3610f565d077966274fd1294831
EOF
      workspace_write_files_super_productivity robin-triceratops.ts.net massimo m@example.com unused m@example.com unused Org/Alpha
    ' _ "$SPARK" >/dev/null 2>&1
  compose=$(cat "${tmp}/home/.config/spark/workspace/docker-compose.yml")
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env")
  sync_env=$(cat "${tmp}/home/.config/spark/workspace/super-productivity.env")
  dockerfile=$(cat "${tmp}/home/.config/spark/workspace/super-productivity-electron/Dockerfile")
  supersync_dockerfile=$(cat "${tmp}/home/.config/spark/workspace/supersync/Dockerfile")
  supersync_patch=$(cat "${tmp}/home/.config/spark/workspace/supersync/spark-initial-passkey.patch")
  headless_patch=$(cat "${tmp}/home/.config/spark/workspace/super-productivity-electron/spark-headless.patch")
  [[ ! -e "${tmp}/home/.config/spark/workspace/super-productivity-gateway.conf" ]] && gateway_absent=1 || gateway_absent=0
  mode=$(stat -c '%a' "${tmp}/home/.config/spark/workspace/super-productivity.env" 2>/dev/null || stat -f '%Lp' "${tmp}/home/.config/spark/workspace/super-productivity.env")
  init_mode=$(stat -c '%a' "${tmp}/home/.config/spark/workspace/init-db.sh" 2>/dev/null || stat -f '%Lp' "${tmp}/home/.config/spark/workspace/init-db.sh")
  rm -rf "$tmp"
  [[ "$env" == *"WORKSPACE_TASK_MANAGER=super-productivity"* ]] &&
    [[ "$env" == *"WORKSPACE_SUPERSYNC_IMAGE=spark/supersync:18.15.1"* ]] &&
    [[ "$env" == *"WORKSPACE_SUPER_PRODUCTIVITY_ELECTRON_IMAGE=spark/super-productivity-electron:18.15.1"* ]] &&
    [[ "$env" == *"WORKSPACE_SUPER_PRODUCTIVITY_VERSION=v18.15.1"* ]] &&
    [[ "$env" == *"WORKSPACE_SUPER_PRODUCTIVITY_COMMIT=014b789c22c9bf75fd7202845639569b61e7cd8e"* ]] &&
    [[ "$env" == *"TASK_MANAGER_URL=https://tasks.robin-triceratops.ts.net"* ]] &&
    [[ "$env" == *"SUPER_PRODUCTIVITY_BROWSER_SYNC_STATUS=pending"* ]] &&
    [[ "$env" == *$'SUPER_PRODUCTIVITY_BROWSER_SYNC_URL=\n'* ]] &&
    [[ "$compose" == *$'  supersync:\n'* ]] &&
    [[ "$compose" == *$'  super-productivity-electron:\n'* ]] &&
    [[ "$compose" != *$'  super-productivity-web:\n'* ]] &&
    [[ "$compose" != *$'  super-productivity-gateway:\n'* ]] &&
    [[ "$compose" != *$'  vikunja:\n'* ]] &&
    [[ "$compose" == *'127.0.0.1:3456:1900'* ]] &&
    [[ "$compose" == *":/var/lib/postgresql"$'\n'* ]] &&
    [[ "$compose" == *"context: ${tmp}/home/.config/spark/workspace/supersync"* ]] &&
    [[ "$compose" != *'super-productivity/super-productivity:latest'* ]] &&
    [[ "$sync_env" == *"PUBLIC_URL=https://tasks.robin-triceratops.ts.net"* ]] &&
    [[ "$sync_env" == *"CORS_ORIGINS=https://tasks.robin-triceratops.ts.net,https://app.super-productivity.com"* ]] &&
    [[ "$sync_env" == *"SUPERSYNC_INTERNAL_URL=http://supersync:1900"* ]] &&
    [[ "$sync_env" == *"SPARK_HEADLESS=1"* ]] &&
    [[ "$dockerfile" == *"TARGETARCH"* ]] &&
    [[ "$dockerfile" == *"git apply --unidiff-zero"* ]] &&
    [[ "$dockerfile" == *"npm ci --ignore-scripts || npm install --ignore-scripts"* ]] &&
    [[ "$dockerfile" == *"xvfb xauth socat"* ]] &&
    [[ "$supersync_dockerfile" == *"packages/super-sync-server"* ]] &&
    [[ "$dockerfile" == *"SUPER_PRODUCTIVITY_VERSION=v18.15.1"* ]] &&
    [[ "$dockerfile" == *"SUPER_PRODUCTIVITY_COMMIT=014b789c22c9bf75fd7202845639569b61e7cd8e"* ]] &&
    [[ "$supersync_dockerfile" == *"SUPER_PRODUCTIVITY_VERSION=v18.15.1"* ]] &&
    [[ "$supersync_dockerfile" == *"SUPER_PRODUCTIVITY_COMMIT=014b789c22c9bf75fd7202845639569b61e7cd8e"* ]] &&
    [[ "$supersync_dockerfile" == *"COPY spark-initial-passkey.patch"* ]] &&
    [[ "$supersync_dockerfile" == *"git apply --check --unidiff-zero /tmp/spark-initial-passkey.patch"* ]] &&
    [[ "$supersync_patch" == *"existingPasskeyCount === 0"* ]] &&
    [[ "$supersync_patch" == *": { tokenVersion: { increment: 1 } })"* ]] &&
    [[ "$headless_patch" != *$'+import { SyncProviderId '* ]] &&
    [[ "$headless_patch" == *"import { SyncWrapperService } from '../../imex/sync/sync-wrapper.service';"* ]] &&
    [[ "$headless_patch" == *"method === 'POST' && path === '/sync'"* ]] &&
    [[ "$headless_patch" == *"const syncResult = await this._syncWrapperService.sync(true);"* ]] &&
    [[ "$headless_patch" == *"synced: syncResult !== 'HANDLED_ERROR'"* ]] &&
    [[ "$gateway_absent" -eq 1 ]] &&
    [[ "$mode" == "600" ]] &&
    [[ "$init_mode" == "644" ]]
}

test_todoist_workspace_files() {
  local tmp compose env postgres_env n8n_env init mode
  tmp=$(mktemp -d)
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_WORKSPACE_TASK_MANAGER=todoist \
    SPARK_WORKSPACE_TAILSCALE_MODE=services SPARK_WORKSPACE_TODOIST_TOKEN=todoist_test_token bash -c '
      source "$1"
      workspace_write_files_todoist robin-triceratops.ts.net massimo m@example.com unused m@example.com unused Org/Alpha
    ' _ "$SPARK" >/dev/null 2>&1
  compose=$(cat "${tmp}/home/.config/spark/workspace/docker-compose.yml")
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env")
  postgres_env=$(cat "${tmp}/home/.config/spark/workspace/postgres.env")
  n8n_env=$(cat "${tmp}/home/.config/spark/workspace/n8n.env")
  init=$(cat "${tmp}/home/.config/spark/workspace/init-db.sh")
  mode=$(stat -c '%a' "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || stat -f '%Lp' "${tmp}/home/.config/spark/workspace/secrets.env")
  rm -rf "$tmp"
  [[ "$env" == *"WORKSPACE_TASK_MANAGER=todoist"* ]] &&
    [[ "$env" == *"TODOIST_API_URL=https://api.todoist.com/api/v1"* ]] &&
    [[ "$env" == *"TODOIST_URL=https://app.todoist.com/app"* ]] &&
    [[ "$env" == *"TODOIST_API_TOKEN=todoist_test_token"* ]] &&
    [[ "$env" == *"TODOIST_API_STATUS=pending"* ]] &&
    [[ "$env" == *"TASK_MANAGER_URL=https://app.todoist.com/app"* ]] &&
    [[ "$compose" == *$'  postgres:\n'* ]] &&
    [[ "$compose" == *$'  n8n:\n'* ]] &&
    [[ "$compose" != *$'  vikunja:\n'* ]] &&
    [[ "$compose" != *$'  supersync:\n'* ]] &&
    [[ "$compose" != *$'  super-productivity-electron:\n'* ]] &&
    [[ "$compose" != *":3456:"* ]] &&
    [[ "$postgres_env" != *"TODOIST"* ]] &&
    [[ "$n8n_env" != *"TODOIST"* ]] &&
    [[ "$init" == *"CREATE DATABASE n8n"* ]] &&
    [[ "$init" != *"CREATE DATABASE vikunja"* ]] &&
    [[ "$init" != *"CREATE DATABASE supersync"* ]] &&
    [[ "$mode" == "600" ]]
}


test_super_productivity_custom_pins_are_preserved() {
  local tmp env
  tmp=$(mktemp -d)
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_WORKSPACE_TASK_MANAGER=super-productivity \
    SPARK_WORKSPACE_TAILSCALE_MODE=services bash -c '
      source "$1"
      mkdir -p "$WORKSPACE_CONFIG_DIR"
      workspace_install_file "$WORKSPACE_ENV_FILE" 600 <<EOF
WORKSPACE_SUPERSYNC_IMAGE=registry.example/supersync:custom
WORKSPACE_SUPER_PRODUCTIVITY_ELECTRON_IMAGE=registry.example/electron:custom
WORKSPACE_SUPER_PRODUCTIVITY_VERSION=v18.14.0
WORKSPACE_SUPER_PRODUCTIVITY_COMMIT=2222222222222222222222222222222222222222
EOF
      workspace_write_files_super_productivity robin-triceratops.ts.net massimo m@example.com unused m@example.com unused Org/Alpha
    ' _ "$SPARK" >/dev/null 2>&1
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env")
  rm -rf "$tmp"
  [[ "$env" == *"WORKSPACE_SUPERSYNC_IMAGE=registry.example/supersync:custom"* ]] &&
    [[ "$env" == *"WORKSPACE_SUPER_PRODUCTIVITY_ELECTRON_IMAGE=registry.example/electron:custom"* ]] &&
    [[ "$env" == *"WORKSPACE_SUPER_PRODUCTIVITY_VERSION=v18.14.0"* ]] &&
    [[ "$env" == *"WORKSPACE_SUPER_PRODUCTIVITY_COMMIT=2222222222222222222222222222222222222222"* ]]
}


test_supersync_reconciles_pre_baseline_migration_history() {
  local tmp log status calls
  tmp=$(mktemp -d)
  log="${tmp}/calls"
  set +e
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_TEST_LOG="$log" bash -c '
      source "$1"
      workspace_supersync_schema_exists() { return 0; }
      workspace_read_env() {
        [[ "$1" == SUPERSYNC_DATABASE_PASSWORD ]] || return 1
        printf "%s\n" secret
      }
      workspace_compose() {
        case " $* " in
          *" test -d prisma/migrations/0_init "*) return 0 ;;
          *" psql "*)
            payload=$(cat)
            [[ "$payload" == *"migration_name = '\''0_init'\''"* ]] || return 1
            [[ "$payload" == *"migration_name <> '\''0_init'\''"* ]] || return 1
            printf "%s\n" legacy
            ;;
          *" migrate resolve --rolled-back 0_init "*) printf "%s\n" rolled-back >> "$SPARK_TEST_LOG" ;;
          *" migrate resolve --applied 0_init "*) printf "%s\n" applied >> "$SPARK_TEST_LOG" ;;
          *) return 1 ;;
        esac
      }
      workspace_supersync_reconcile_baseline_migration
    ' _ "$SPARK" >/dev/null 2>&1
  status=$?
  set -e
  calls=$(cat "$log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] && [[ "$calls" == $'rolled-back\napplied' ]]
}


test_supersync_baseline_reconciliation_is_idempotent() {
  local tmp log status
  tmp=$(mktemp -d)
  log="${tmp}/calls"
  set +e
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_TEST_LOG="$log" bash -c '
      source "$1"
      workspace_supersync_schema_exists() { return 0; }
      workspace_read_env() { printf "%s\n" secret; }
      workspace_compose() {
        case " $* " in
          *" test -d prisma/migrations/0_init "*) return 0 ;;
          *" psql "*) cat >/dev/null; printf "%s\n" applied ;;
          *" migrate resolve "*) printf "%s\n" unexpected >> "$SPARK_TEST_LOG"; return 1 ;;
          *) return 1 ;;
        esac
      }
      workspace_supersync_reconcile_baseline_migration
    ' _ "$SPARK" >/dev/null 2>&1
  status=$?
  set -e
  [[ ! -e "$log" ]] || [[ ! -s "$log" ]]
  local no_calls=$?
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] && [[ "$no_calls" -eq 0 ]]
}


test_supersync_baseline_reconciliation_fails_closed_without_history() {
  local tmp log status
  tmp=$(mktemp -d)
  log="${tmp}/calls"
  set +e
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_TEST_LOG="$log" bash -c '
      source "$1"
      workspace_supersync_schema_exists() { return 0; }
      workspace_read_env() { printf "%s\n" secret; }
      workspace_compose() {
        case " $* " in
          *" test -d prisma/migrations/0_init "*) return 0 ;;
          *" psql "*) cat >/dev/null; printf "%s\n" unknown ;;
          *" migrate resolve "*) printf "%s\n" unsafe >> "$SPARK_TEST_LOG"; return 0 ;;
          *) return 1 ;;
        esac
      }
      workspace_supersync_reconcile_baseline_migration
    ' _ "$SPARK" >/dev/null 2>&1
  status=$?
  set -e
  [[ ! -e "$log" ]] || [[ ! -s "$log" ]]
  local no_calls=$?
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] && [[ "$no_calls" -eq 0 ]]
}


test_supersync_user_ready_uses_stdin_query() {
  local tmp status
  tmp=$(mktemp -d)
  set +e
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama bash -c '
      source "$1"
      workspace_read_env() {
        case "$1" in
          SUPER_PRODUCTIVITY_USER_EMAIL) printf "%s\n" m@example.com ;;
          SUPERSYNC_DATABASE_PASSWORD) printf "%s\n" secret ;;
          *) return 1 ;;
        esac
      }
      workspace_compose() {
        [[ " $* " != *" -c "* ]] || return 1
        payload=$(cat)
        [[ "$payload" == *"FROM users"* ]] || return 1
        [[ "$payload" == *"lower(:'\''email'\'')"* ]] || return 1
        printf "%s\n" 1:0
      }
      workspace_supersync_user_ready
    ' _ "$SPARK" >/dev/null 2>&1
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

test_supersync_initial_passkey_enrollment_url() {
  local tmp out
  tmp=$(mktemp -d)
  out=$(HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama bash -c '
      source "$1"
      workspace_read_env() {
        [[ "$1" == SUPERSYNC_DATABASE_PASSWORD ]] || return 1
        printf "%s\n" secret
      }
      workspace_random_hex_token() {
        printf "%064d\n" 0
      }
      workspace_task_manager_url() {
        printf "%s\n" https://tasks.example.ts.net
      }
      workspace_compose() {
        payload=$(cat)
        [[ "$payload" == *"NOT EXISTS (SELECT 1 FROM passkeys"* ]] || return 1
        [[ "$payload" == *"+ 900000"* ]] || return 1
        [[ "$payload" != *"token_version"* ]] || return 1
        printf "%s\n" 1
      }
      workspace_supersync_create_passkey_enrollment_url m@example.com
    ' _ "$SPARK" 2>/dev/null)
  rm -rf "$tmp"
  [[ "$out" == "https://tasks.example.ts.net/recover-passkey?token=$(printf '%064d' 0)" ]]
}

test_super_productivity_sync_access_uses_temporary_pager() {
  local tmp out page token encryption
  tmp=$(mktemp -d)
  token=super-secret-access-token
  encryption=super-secret-encryption-key
  mkdir -p "${tmp}/home/.config/spark/workspace"
  cat > "${tmp}/home/.config/spark/workspace/secrets.env" <<EOF
WORKSPACE_TASK_MANAGER=super-productivity
TASK_MANAGER_URL=https://tasks.example.ts.net
SUPER_PRODUCTIVITY_USER_EMAIL=m@example.com
SUPERSYNC_ACCESS_TOKEN=${token}
SUPERSYNC_ENCRYPTION_PASSWORD=${encryption}
EOF
  out=$(HOME="${tmp}/home" PAGER_CAPTURE="${tmp}/pager" bash -c '
    source "$1"
    less() { [[ "$LESSHISTFILE" == "-" ]] && cat > "$PAGER_CAPTURE"; }
    WORKSPACE_SUPERSYNC_PASSKEY_ENROLLMENT_URL=https://tasks.example.ts.net/recover-passkey?token=temporary
    workspace_show_super_productivity_sync_access
  ' _ "$SPARK" 2>&1)
  page=$(cat "${tmp}/pager")
  rm -rf "$tmp"
  [[ "$out" != *"$token"* && "$out" != *"$encryption"* ]]
  [[ "$page" == *"$token"* && "$page" == *"$encryption"* ]]
  [[ "$page" == *"https://tasks.example.ts.net"* ]]
  [[ "$page" == *"recover-passkey?token=temporary"* ]]
}

test_super_productivity_onboarding_verifies_round_trip() {
  local tmp out state
  tmp=$(mktemp -d)
  out=$(printf '\n\nSYNCED\n' | HOME="${tmp}/home" STATE_FILE="${tmp}/state" bash -c '
    source "$1"
    SETUP_FAILED=()
    is_interactive() { return 0; }
    workspace_task_manager() { printf "%s\n" super-productivity; }
    passkey_checks=0
    workspace_supersync_passkey_ready() {
      passkey_checks=$((passkey_checks + 1))
      [[ "$passkey_checks" -gt 1 ]]
    }
    workspace_super_productivity_browser_sync_ready() { return 1; }
    workspace_supersync_create_passkey_enrollment_url() {
      printf "%s\n" https://tasks.example.ts.net/recover-passkey?token=temporary
    }
    workspace_show_super_productivity_sync_access() {
      [[ "$WORKSPACE_SUPERSYNC_PASSKEY_ENROLLMENT_URL" == *"temporary"* ]]
    }
    workspace_task_manager_url() { printf "%s\n" https://tasks.example.ts.net; }
    workspace_read_env() {
      [[ "$1" == SUPER_PRODUCTIVITY_USER_EMAIL ]] && printf "%s\n" m@example.com
    }
    workspace_random_hex_token() { printf "%s\n" 1234567890abcdef; }
    workspace_wait_for_super_productivity_sync_task() {
      [[ "$1" == spark-sync-check-1234567890 ]] && printf "%s\n" task-1
    }
    workspace_wait_for_super_productivity_sync_ready() { return 0; }
    workspace_delete_super_productivity_sync_task() { [[ "$1" == task-1 ]]; }
    workspace_wait_for_supersync_task_delete() { [[ "$1" == task-1 ]]; }
    workspace_set_env_key() { printf "%s=%s\n" "$1" "$2" >> "$STATE_FILE"; }
    workspace_complete_super_productivity_browser_sync
  ' _ "$SPARK" 2>&1)
  state=$(cat "${tmp}/state")
  rm -rf "$tmp"
  [[ "$out" == *"Browser-to-Electron SuperSync verified"* ]]
  [[ "$out" == *"verified in both directions"* ]]
  [[ "$state" == *"SUPER_PRODUCTIVITY_BROWSER_SYNC_STATUS=verified"* ]]
  [[ "$state" == *"SUPER_PRODUCTIVITY_BROWSER_SYNC_URL=https://tasks.example.ts.net"* ]]
}

test_super_productivity_onboarding_retries_verification_in_place() {
  local tmp out state deletes delete_checks sync_triggers
  tmp=$(mktemp -d)
  out=$(printf '\nRETRY\n\nSYNCED\n' | HOME="${tmp}/home" STATE_FILE="${tmp}/state" DELETE_FILE="${tmp}/deletes" DELETE_CHECK_FILE="${tmp}/delete-checks" SYNC_TRIGGER_FILE="${tmp}/sync-triggers" bash -c '
    source "$1"
    SETUP_FAILED=()
    is_interactive() { return 0; }
    workspace_task_manager() { printf "%s\n" super-productivity; }
    workspace_supersync_passkey_ready() { return 0; }
    workspace_super_productivity_browser_sync_ready() { return 1; }
    workspace_show_super_productivity_sync_access() { return 0; }
    workspace_task_manager_url() { printf "%s\n" https://tasks.example.ts.net; }
    workspace_read_env() {
      [[ "$1" == SUPER_PRODUCTIVITY_USER_EMAIL ]] && printf "%s\n" m@example.com
    }
    workspace_random_hex_token() { printf "%s\n" 1234567890abcdef; }
    workspace_wait_for_super_productivity_sync_task() { printf "%s\n" task-1; }
    workspace_delete_super_productivity_sync_task() {
      local deletes=0 triggers=0
      [[ -f "$DELETE_FILE" ]] && deletes=$(wc -l < "$DELETE_FILE")
      [[ -f "$SYNC_TRIGGER_FILE" ]] && triggers=$(wc -l < "$SYNC_TRIGGER_FILE")
      [[ "$triggers" -eq $((deletes * 2 + 1)) ]] || return 1
      printf "delete\n" >> "$DELETE_FILE"
    }
    workspace_trigger_super_productivity_sync() {
      printf "triggered\n" >> "$SYNC_TRIGGER_FILE"
    }
    workspace_supersync_task_delete_recorded() {
      local deletes triggers
      printf "checked\n" >> "$DELETE_CHECK_FILE"
      [[ -f "$SYNC_TRIGGER_FILE" ]] || return 1
      deletes=$(wc -l < "$DELETE_FILE")
      triggers=$(wc -l < "$SYNC_TRIGGER_FILE")
      [[ "$triggers" -ge $((deletes * 2)) ]]
    }
    sleep() { :; }
    workspace_set_env_key() { printf "%s=%s\n" "$1" "$2" >> "$STATE_FILE"; }
    workspace_complete_super_productivity_browser_sync
  ' _ "$SPARK" 2>&1)
  state=$(cat "${tmp}/state" 2>/dev/null || true)
  deletes=$(wc -l < "${tmp}/deletes" 2>/dev/null || printf '0')
  delete_checks=$(wc -l < "${tmp}/delete-checks" 2>/dev/null || printf '0')
  if [[ -f "${tmp}/sync-triggers" ]]; then
    sync_triggers=$(wc -l < "${tmp}/sync-triggers")
  else
    sync_triggers=0
  fi
  rm -rf "$tmp"
  [[ "$out" == *"Retrying only the browser sync verification"* ]]
  [[ "$out" == *"Electron-to-SuperSync deletion verified"* ]]
  [[ "$out" == *"verified in both directions"* ]]
  [[ "$deletes" -eq 2 ]]
  [[ "$delete_checks" -eq 4 ]]
  [[ "$sync_triggers" -eq 4 ]]
  [[ "$state" == *"SUPER_PRODUCTIVITY_BROWSER_SYNC_STATUS=verified"* ]]
}

test_workspace_summary_uses_super_productivity_resume_hint() {
  local tmp out
  tmp=$(mktemp -d)
  out=$(HOME="$tmp/home" bash -c '
    source "$1"
    SETUP_FAILED=("Electron-to-browser SuperSync was not confirmed")
    SETUP_SKIPPED=()
    WORKSPACE_SETUP_RESUME_HINT="Resume only the Super Productivity browser sync verification."
    workspace_summary
  ' _ "$SPARK" 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Resume only the Super Productivity browser sync verification."* ]]
  [[ "$out" != *"Fix them and re-run"* ]]
}

test_super_productivity_onboarding_requires_interactive_terminal() {
  local out status
  set +e
  out=$(bash -c '
    source "$1"
    SETUP_FAILED=()
    is_interactive() { return 1; }
    workspace_task_manager() { printf "%s\n" super-productivity; }
    workspace_supersync_passkey_ready() { return 0; }
    workspace_super_productivity_browser_sync_ready() { return 1; }
    workspace_complete_super_productivity_browser_sync
  ' _ "$SPARK" 2>&1)
  status=$?
  set -e
  [[ "$status" -ne 0 ]]
  [[ "$out" == *"requires an interactive terminal"* ]]
}

test_workspace_preserves_legacy_postgres_mount() {
  local tmp target
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/home/.local/share/spark/workspace/postgres"
  printf '17\n' > "${tmp}/home/.local/share/spark/workspace/postgres/PG_VERSION"
  target=$(HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama bash -c '
      source "$1"
      workspace_postgres_volume_target
    ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$target" == "/var/lib/postgresql/data" ]]
}

test_super_productivity_rejects_http_ports_mode() {
  local tmp out status
  tmp=$(mktemp -d)
  set +e
  out=$(HOME="${tmp}/home" SPARK_WORKSPACE_TASK_MANAGER=vikunja "$SPARK" ws setup \
    --task-manager super-productivity --tailscale-mode ports --yes 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] && [[ "$out" == *"SuperSync requires HTTPS"* ]]
}

test_workspace_interactive_task_manager_selector() {
  local tmp super_productivity vikunja todoist kept migrated cancelled status
  tmp=$(mktemp -d)
  super_productivity=$(printf '\n1\n' | SPARK_WORKSPACE_TASK_MANAGER=vikunja HOME="${tmp}/home" bash -c '
    source "$1"
    is_interactive() { return 0; }
    workspace_select_task_manager "" "" 0
  ' _ "$SPARK" 2>"${tmp}/new.err")
  vikunja=$(printf '2\n' | HOME="${tmp}/home" bash -c '
    source "$1"
    is_interactive() { return 0; }
    workspace_select_task_manager "" "" 0
  ' _ "$SPARK" 2>/dev/null)
  todoist=$(printf '3\n' | HOME="${tmp}/home" bash -c '
    source "$1"
    is_interactive() { return 0; }
    workspace_select_task_manager "" "" 0
  ' _ "$SPARK" 2>/dev/null)
  kept=$(printf '\n1\n' | HOME="${tmp}/home" bash -c '
    source "$1"
    is_interactive() { return 0; }
    workspace_select_task_manager "" super-productivity 0
  ' _ "$SPARK" 2>/dev/null)
  migrated=$(printf '2\nMIGRATE\n' | HOME="${tmp}/home" bash -c '
    source "$1"
    is_interactive() { return 0; }
    workspace_select_task_manager "" super-productivity 0
  ' _ "$SPARK" 2>"${tmp}/migration.err")
  set +e
  cancelled=$(printf '2\nno\n' | HOME="${tmp}/home" bash -c '
    source "$1"
    is_interactive() { return 0; }
    workspace_select_task_manager "" super-productivity 0
  ' _ "$SPARK" 2>&1)
  status=$?
  set -e
  [[ "$super_productivity" == "super-productivity" ]]
  [[ "$vikunja" == "vikunja" ]]
  [[ "$todoist" == "todoist" ]]
  [[ "$kept" == "super-productivity" ]]
  [[ "$migrated" == "vikunja" ]]
  [[ "$status" -ne 0 && "$cancelled" == *"migration cancelled"* ]]
  grep -q "There is no default" "${tmp}/new.err"
  grep -q "complete teardown" "${tmp}/migration.err"
  grep -q "No backup will be created" "${tmp}/migration.err"
  rm -rf "$tmp"
}


test_workspace_requires_explicit_noninteractive_task_manager() {
  local tmp out status
  tmp=$(mktemp -d)
  set +e
  out=$(HOME="${tmp}/home" SPARK_WORKSPACE_TASK_MANAGER=super-productivity \
    "$SPARK" ws setup --yes --check --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]]
  [[ "$out" == *"Task manager selection is required"* ]]
  [[ "$out" == *"--task-manager vikunja"* ]]
}

test_workspace_remote_task_manager_detection() {
  local out
  out=$(bash -c '
    source "$1"
    open_remote() { return 0; }
    remote_in() {
      cat >/dev/null
      printf "%s\n" super-productivity
      return 1
    }
    close_remote() { return 0; }
    workspace_remote_persisted_task_manager user@example.test
  ' _ "$SPARK")
  [[ "$out" == "super-productivity" ]]
}

test_workspace_persisted_task_manager_ignores_runtime_override() {
  local tmp out
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/home/.config/spark/workspace"
  printf '%s\n' 'WORKSPACE_TASK_MANAGER=super-productivity' \
    > "${tmp}/home/.config/spark/workspace/secrets.env"
  out=$(HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama bash -c '
      source "$1"
      printf "persisted=%s\n" "$(workspace_persisted_task_manager)"
      SPARK_WORKSPACE_TASK_MANAGER=vikunja
      printf "effective=%s\n" "$(workspace_task_manager)"
    ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$out" == $'persisted=super-productivity\neffective=vikunja' ]]
}

test_workspace_vikunja_secret_is_manager_scoped() {
  local tmp out
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/home/.config/spark/workspace" "${tmp}/home/.local/share/spark/workspace/postgres"
  printf '%s\n' 'WORKSPACE_TASK_MANAGER=super-productivity' \
    > "${tmp}/home/.config/spark/workspace/secrets.env"
  printf '%s\n' '18' > "${tmp}/home/.local/share/spark/workspace/postgres/PG_VERSION"
  out=$(HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama bash -c '
      source "$1"
      workspace_random_secret() { printf "generated-secret\n"; }
      printf "generated=%s\n" "$(workspace_vikunja_service_secret)"
      printf "%s\n" "WORKSPACE_TASK_MANAGER=vikunja" > "$WORKSPACE_ENV_FILE"
      if workspace_vikunja_service_secret >/dev/null; then
        printf "unguarded\n"
      else
        printf "guarded\n"
      fi
      printf "%s\n" "VIKUNJA_SERVICE_SECRET=old-secret" > "$WORKSPACE_VIKUNJA_ENV_FILE"
      printf "restored=%s\n" "$(workspace_vikunja_service_secret)"
    ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$out" == $'generated=generated-secret\nguarded\nrestored=old-secret' ]]
}


test_workspace_selects_abandoned_task_manager_for_teardown() {
  local tmp out
  tmp=$(mktemp -d)
  out=$(HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama bash -c '
      source "$1"
      printf "switch=%s\n" "$(workspace_teardown_task_manager_candidate super-productivity "" vikunja)"
      printf "pending=%s\n" "$(workspace_teardown_task_manager_candidate vikunja super-productivity vikunja)"
      workspace_task_manager_artifacts_exist() { [[ "$1" == vikunja ]]; }
      printf "legacy=%s\n" "$(workspace_teardown_task_manager_candidate "" "" super-productivity)"
      workspace_task_manager_artifacts_exist() { [[ "$1" == todoist ]]; }
      printf "hosted=%s\n" "$(workspace_teardown_task_manager_candidate "" "" vikunja)"
    ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$out" == $'switch=super-productivity\npending=super-productivity\nlegacy=vikunja\nhosted=todoist' ]]
}

test_workspace_task_manager_teardown_removes_images() {
  local tmp log out calls
  tmp=$(mktemp -d)
  log="${tmp}/calls"
  out=$(HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_TEST_LOG="$log" bash -c '
      source "$1"
      workspace_read_env() {
        case "$1" in
          WORKSPACE_VIKUNJA_IMAGE) printf "custom/vikunja:7\n" ;;
          WORKSPACE_SUPERSYNC_IMAGE) printf "custom/supersync:7\n" ;;
          WORKSPACE_SUPER_PRODUCTIVITY_ELECTRON_IMAGE) printf "custom/electron:7\n" ;;
          *) return 1 ;;
        esac
      }
      docker() {
        case "$*" in
          "image ls --format {{.Repository}}:{{.Tag}}")
            printf "vikunja/vikunja:0.24.6\nspark/supersync:18.7.0\nspark/super-productivity-electron:18.7.0\nunrelated/image:1\n"
            ;;
          "inspect --format {{.Config.Image}} workspace-vikunja") printf "container/vikunja:7\n" ;;
          "inspect --format {{.Image}} workspace-vikunja") printf "sha256:vikunja\n" ;;
          "inspect --format {{.Config.Image}} workspace-supersync") printf "container/supersync:7\n" ;;
          "inspect --format {{.Image}} workspace-supersync") printf "sha256:supersync\n" ;;
          "inspect --format {{.Config.Image}} workspace-super-productivity-electron") printf "container/electron:7\n" ;;
          "inspect --format {{.Image}} workspace-super-productivity-electron") printf "sha256:electron\n" ;;
          image\ inspect\ *) return 0 ;;
          image\ rm\ -f\ *) printf "%s\n" "$*" >> "$SPARK_TEST_LOG" ;;
          *) return 1 ;;
        esac
      }
      vikunja=$(workspace_task_manager_teardown_images vikunja)
      super_productivity=$(workspace_task_manager_teardown_images super-productivity)
      printf "vikunja=%s\n" "$vikunja"
      printf "super-productivity=%s\n" "$super_productivity"
      workspace_remove_task_manager_images "$vikunja"
      workspace_remove_task_manager_images "$super_productivity"
      workspace_read_env() {
        case "$1" in
          WORKSPACE_TASK_MANAGER_TEARDOWN_PENDING) printf "vikunja\n" ;;
          WORKSPACE_TASK_MANAGER_TEARDOWN_IMAGES) printf "stored:image\n" ;;
          *) return 1 ;;
        esac
      }
      printf "stored=%s\n" "$(workspace_task_manager_teardown_images vikunja)"
      printf "mismatch=%s\n" "$(workspace_task_manager_teardown_images super-productivity)"
    ' _ "$SPARK")
  calls=$(cat "$log")
  rm -rf "$tmp"
  [[ "$out" == *"vikunja=custom/vikunja:7,container/vikunja:7,sha256:vikunja,vikunja/vikunja:0.24.6,vikunja/vikunja:latest"* ]] &&
    [[ "$out" == *"super-productivity=custom/supersync:7,custom/electron:7,container/supersync:7,sha256:supersync,container/electron:7,sha256:electron,spark/supersync:18.7.0,spark/super-productivity-electron:18.7.0,spark/supersync:18.15.1,spark/super-productivity-electron:18.15.1"* ]] &&
    [[ "$out" == *"stored=stored:image"* ]] &&
    [[ "$out" == *"mismatch=container/supersync:7,sha256:supersync,container/electron:7,sha256:electron"* ]] &&
    [[ "$calls" == *"image rm -f sha256:vikunja"* ]] &&
    [[ "$calls" == *"image rm -f sha256:supersync"* ]] &&
    [[ "$calls" == *"image rm -f sha256:electron"* ]] &&
    [[ "$calls" == *"image rm -f spark/supersync:18.7.0"* ]] &&
    [[ "$calls" == *"image rm -f spark/super-productivity-electron:18.7.0"* ]]
}


test_workspace_task_manager_teardown_covers_services_and_data() {
  local tmp log calls
  tmp=$(mktemp -d)
  log="${tmp}/calls"
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_TEST_LOG="$log" bash -c '
      source "$1"
      workspace_cleanup_abandoned_hermes_access() { printf "hermes:%s\n" "$1" >> "$SPARK_TEST_LOG"; }
      workspace_drop_task_manager_database() { printf "database:%s\n" "$1" >> "$SPARK_TEST_LOG"; }
      workspace_remove_managed_path() { printf "remove:%s\n" "$1" >> "$SPARK_TEST_LOG"; }
      docker() { printf "docker:%s\n" "$*" >> "$SPARK_TEST_LOG"; }
      workspace_cleanup_abandoned_task_manager super-productivity
      workspace_cleanup_abandoned_task_manager vikunja
    ' _ "$SPARK" >/dev/null 2>&1
  calls=$(cat "$log")
  rm -rf "$tmp"
  [[ "$calls" == *"hermes:super-productivity"* ]] &&
    [[ "$calls" == *"database:super-productivity"* ]] &&
    [[ "$calls" == *"docker:rm -f workspace-supersync workspace-super-productivity-electron"* ]] &&
    [[ "$calls" == *"remove:${tmp}/home/.local/share/spark/workspace/super-productivity-electron"* ]] &&
    [[ "$calls" == *"remove:${tmp}/home/.config/spark/workspace/super-productivity.env"* ]] &&
    [[ "$calls" == *"remove:${tmp}/home/.config/spark/workspace/supersync"* ]] &&
    [[ "$calls" == *"remove:${tmp}/home/.config/spark/workspace/super-productivity-electron"* ]] &&
    [[ "$calls" == *"hermes:vikunja"* ]] &&
    [[ "$calls" == *"database:vikunja"* ]] &&
    [[ "$calls" == *"docker:rm -f workspace-vikunja"* ]] &&
    [[ "$calls" == *"remove:${tmp}/home/.local/share/spark/workspace/vikunja-files"* ]] &&
    [[ "$calls" == *"remove:${tmp}/home/.config/spark/workspace/vikunja.env"* ]]
}


test_workspace_task_manager_teardown_stops_before_data_removal() {
  local tmp log calls status
  tmp=$(mktemp -d)
  log="${tmp}/calls"
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_TEST_LOG="$log" bash -c '
      source "$1"
      workspace_cleanup_abandoned_hermes_access() { return 1; }
      workspace_remove_task_manager_images() { printf "images\n" >> "$SPARK_TEST_LOG"; }
      workspace_drop_task_manager_database() { printf "database:%s\n" "$1" >> "$SPARK_TEST_LOG"; }
      workspace_remove_managed_path() { printf "remove:%s\n" "$1" >> "$SPARK_TEST_LOG"; }
      docker() { printf "docker:%s\n" "$*" >> "$SPARK_TEST_LOG"; }
      ! workspace_teardown_super_productivity
      ! workspace_teardown_vikunja
      ! workspace_teardown_todoist
    ' _ "$SPARK" >/dev/null 2>&1
  status=$?
  calls=$(cat "$log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] && [[ -z "$calls" ]]
}


test_workspace_task_manager_teardown_removes_hermes_access() {
  local tmp log calls
  tmp=$(mktemp -d)
  log="${tmp}/calls"
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_TEST_LOG="$log" bash -c '
      source "$1"
      openshell() { printf "openshell:%s\n" "$*" >> "$SPARK_TEST_LOG"; }
      nemohermes() { printf "nemohermes:%s\n" "$*" >> "$SPARK_TEST_LOG"; }
      workspace_stop_hermes_vikunja_proxy() { printf "%s\n" stop-vikunja-proxy >> "$SPARK_TEST_LOG"; }
      workspace_stop_hermes_super_productivity_proxy() { printf "%s\n" stop-super-productivity-proxy >> "$SPARK_TEST_LOG"; }
      workspace_hermes_vikunja_provider_attached() { return 0; }
      workspace_hermes_vikunja_provider_exists() { return 0; }
      workspace_hermes_todoist_provider_attached() { return 0; }
      workspace_hermes_todoist_provider_exists() { return 0; }
      workspace_remove_managed_path() { printf "remove:%s\n" "$1" >> "$SPARK_TEST_LOG"; }
      workspace_cleanup_abandoned_hermes_access vikunja
      workspace_cleanup_abandoned_hermes_access super-productivity
      workspace_cleanup_abandoned_hermes_access todoist
    ' _ "$SPARK" >/dev/null 2>&1
  calls=$(cat "$log")
  rm -rf "$tmp"
  [[ "$calls" == *"stop-vikunja-proxy"* ]] &&
    [[ "$calls" == *"openshell:policy update hermes --remove-rule spark-vikunja-api --wait"* ]] &&
    [[ "$calls" == *"openshell:sandbox provider detach hermes spark-vikunja"* ]] &&
    [[ "$calls" == *"openshell:provider delete spark-vikunja"* ]] &&
    [[ "$calls" == *"nemohermes:hermes skill remove vikunja"* ]] &&
    [[ "$calls" == *"remove:${tmp}/home/.config/spark/workspace/hermes-skills/vikunja"* ]] &&
    [[ "$calls" == *"stop-super-productivity-proxy"* ]] &&
    [[ "$calls" == *"openshell:policy update hermes --remove-rule spark-super-productivity-api --wait"* ]] &&
    [[ "$calls" == *"nemohermes:hermes skill remove super-productivity"* ]] &&
    [[ "$calls" == *"remove:${tmp}/home/.config/spark/workspace/hermes-skills/super-productivity"* ]] &&
    [[ "$calls" == *"openshell:policy update hermes --remove-rule spark-todoist-api --wait"* ]] &&
    [[ "$calls" == *"openshell:sandbox provider detach hermes spark-todoist"* ]] &&
    [[ "$calls" == *"openshell:provider delete spark-todoist"* ]] &&
    [[ "$calls" == *"nemohermes:hermes skill remove todoist"* ]] &&
    [[ "$calls" == *"remove:${tmp}/home/.config/spark/workspace/hermes-skills/todoist"* ]] &&
    [[ "$calls" != *"gateway restart"* ]]
}


test_workspace_task_manager_teardown_drops_database_and_role() {
  local tmp vikunja_sql supersync_sql
  tmp=$(mktemp -d)
  vikunja_sql=$(HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama bash -c '
      source "$1"
      workspace_postgres_psql() { cat; }
      workspace_drop_task_manager_database vikunja
    ' _ "$SPARK")
  supersync_sql=$(HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama bash -c '
      source "$1"
      workspace_postgres_psql() { cat; }
      workspace_drop_task_manager_database super-productivity
    ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$vikunja_sql" == *"datname = 'vikunja'"* ]] &&
    [[ "$vikunja_sql" == *'DROP DATABASE IF EXISTS "vikunja";'* ]] &&
    [[ "$vikunja_sql" == *'DROP ROLE IF EXISTS "vikunja";'* ]] &&
    [[ "$supersync_sql" == *"datname = 'supersync'"* ]] &&
    [[ "$supersync_sql" == *'DROP DATABASE IF EXISTS "supersync";'* ]] &&
    [[ "$supersync_sql" == *'DROP ROLE IF EXISTS "supersync";'* ]]
}


test_workspace_task_manager_teardown_waits_and_retries() {
  local tmp log status calls env
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/home/.config/spark/workspace"
  printf '%s\n' 'WORKSPACE_TASK_MANAGER=super-productivity' \
    'WORKSPACE_TASK_MANAGER_TEARDOWN_PENDING=vikunja' \
    'WORKSPACE_TASK_MANAGER_TEARDOWN_IMAGES=vikunja/vikunja:1,sha256:old' \
    > "${tmp}/home/.config/spark/workspace/secrets.env"
  log="${tmp}/calls"
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_TEST_LOG="$log" bash -c '
      source "$1"
      workspace_cleanup_abandoned_task_manager() {
        printf "cleanup:%s:%s\n" "$1" "$2" >> "$SPARK_TEST_LOG"
        [[ "${SPARK_TEST_CLEANUP_FAIL:-0}" != 1 ]]
      }
      workspace_hermes_super_productivity_api_ready() { return 0; }
      SETUP_FAILED=(new-manager-failed)
      workspace_finalize_task_manager_teardown vikunja super-productivity
      [[ ! -e "$SPARK_TEST_LOG" ]]
      [[ "$(workspace_read_env WORKSPACE_TASK_MANAGER_TEARDOWN_PENDING)" == vikunja ]]
      [[ "$(workspace_read_env WORKSPACE_TASK_MANAGER_TEARDOWN_IMAGES)" == "vikunja/vikunja:1,sha256:old" ]]
      SETUP_FAILED=()
      SPARK_TEST_CLEANUP_FAIL=1
      ! workspace_finalize_task_manager_teardown vikunja super-productivity
      [[ "$(workspace_read_env WORKSPACE_TASK_MANAGER_TEARDOWN_PENDING)" == vikunja ]]
      [[ "$(workspace_read_env WORKSPACE_TASK_MANAGER_TEARDOWN_IMAGES)" == "vikunja/vikunja:1,sha256:old" ]]
      SPARK_TEST_CLEANUP_FAIL=0
      workspace_finalize_task_manager_teardown vikunja super-productivity
      [[ -z "$(workspace_read_env WORKSPACE_TASK_MANAGER_TEARDOWN_PENDING)" ]]
      [[ -z "$(workspace_read_env WORKSPACE_TASK_MANAGER_TEARDOWN_IMAGES)" ]]
    ' _ "$SPARK" >/dev/null 2>&1
  status=$?
  calls=$(cat "$log" 2>/dev/null || true)
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env")
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$calls" == $'cleanup:vikunja:vikunja/vikunja:1,sha256:old\ncleanup:vikunja:vikunja/vikunja:1,sha256:old' ]] &&
    [[ "$env" != *"WORKSPACE_TASK_MANAGER_TEARDOWN_PENDING="* ]] &&
    [[ "$env" != *"WORKSPACE_TASK_MANAGER_TEARDOWN_IMAGES="* ]]
}

test_workspace_task_manager_teardown_covers_all_transitions() {
  local tmp log status calls
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/home/.config/spark/workspace"
  log="${tmp}/calls"
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_TEST_LOG="$log" bash -c '
      source "$1"
      workspace_cleanup_abandoned_task_manager() {
        printf "%s->%s\n" "$1" "$SPARK_TEST_CURRENT" >> "$SPARK_TEST_LOG"
      }
      workspace_hermes_vikunja_api_ready() { [[ "$SPARK_TEST_CURRENT" == vikunja ]]; }
      workspace_hermes_super_productivity_api_ready() { [[ "$SPARK_TEST_CURRENT" == super-productivity ]]; }
      workspace_hermes_todoist_api_ready() { [[ "$SPARK_TEST_CURRENT" == todoist ]]; }
      sleep() { :; }
      SETUP_FAILED=()
      for transition in \
        vikunja:super-productivity vikunja:todoist \
        super-productivity:vikunja super-productivity:todoist \
        todoist:vikunja todoist:super-productivity; do
        abandoned=${transition%%:*}
        SPARK_TEST_CURRENT=${transition#*:}
        workspace_set_env_key WORKSPACE_TASK_MANAGER_TEARDOWN_PENDING "$abandoned"
        workspace_finalize_task_manager_teardown "$abandoned" "$SPARK_TEST_CURRENT"
        [[ -z "$(workspace_read_env WORKSPACE_TASK_MANAGER_TEARDOWN_PENDING)" ]]
      done
    ' _ "$SPARK" >/dev/null 2>&1
  status=$?
  calls=$(cat "$log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$calls" == $'vikunja->super-productivity\nvikunja->todoist\nsuper-productivity->vikunja\nsuper-productivity->todoist\ntodoist->vikunja\ntodoist->super-productivity' ]]
}


test_workspace_remove_managed_path_rejects_broad_targets() {
  local tmp status
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/home/.config/spark/workspace/allowed" "${tmp}/outside"
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama bash -c '
      source "$1"
      workspace_remove_managed_path "$WORKSPACE_CONFIG_DIR/allowed"
      [[ ! -e "$WORKSPACE_CONFIG_DIR/allowed" ]]
      ! workspace_remove_managed_path "$WORKSPACE_CONFIG_DIR"
      ! workspace_remove_managed_path "$2/outside"
      [[ -d "$2/outside" ]]
    ' _ "$SPARK" "$tmp"
  status=$?
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

test_doctor_reports_no_ngc_image() {
  local tmp fake_bin output
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" doctor 2>&1)
  rm -rf "$tmp"

  [[ "$output" == *"NGC container"* ]] &&
    [[ "$output" == *"vLLM image not pulled"* ]] &&
    [[ "$output" == *"checks passed"* ]]
}

test_doctor_skips_blocked_ngc_vllm_image() {
  local tmp fake_bin output
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_DOCKER_IMAGE=$'nvcr.io/nvidia/vllm:26.06-py3\nnvcr.io/nvidia/vllm:26.05-py3' \
    "$SPARK" doctor --verbose 2>&1)
  rm -rf "$tmp"

  [[ "$output" == *"NGC container"* ]] &&
    [[ "$output" == *"nvcr.io/nvidia/vllm:26.05-py3"* ]] &&
    [[ "$output" != *"NGC container: nvcr.io/nvidia/vllm:26.06-py3"* ]]
}

test_vllm_image_override_wins() {
  local tmp fake_bin output
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_VLLM_IMAGE="eugr/spark-vllm:latest" \
    "$SPARK" doctor --verbose 2>&1)
  rm -rf "$tmp"

  [[ "$output" == *"NGC container"* ]] && [[ "$output" == *"eugr/spark-vllm:latest"* ]]
}

test_doctor_reports_bad_hf_cache_permissions() {
  local tmp fake_bin output bad
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  bad="${tmp}/home/.cache/huggingface/hub/models--Org--Bad/.no_exist/x"
  mkdir -p "$(dirname "$bad")"
  : > "$bad"
  chmod a-w "$bad"
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" doctor 2>&1)
  chmod u+w "$bad"
  rm -rf "$tmp"

  [[ "$output" == *"HF cache permissions"* ]] &&
    [[ "$output" == *"not writable"* ]] &&
    [[ "$output" == *"sudo chown"* ]]
}

test_setup_check_reports_incomplete() {
  local tmp fake_bin output status
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home"

  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" setup --check </dev/null 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [[ "$status" -ne 0 ]] &&
    [[ "$output" == *"Setup incomplete"* ]] &&
    [[ "$output" != *"Setup complete"* ]]
}

test_ctx_sudo_write_separates_password_from_content() {
  local tmp target content status=0
  tmp=$(mktemp -d)
  target="${tmp}/target.conf"
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cuda-unified SPARK_BACKEND=vllm bash -c '
      source "$1"
      sudo() {
        while [[ $# -gt 0 ]]; do
          case "$1" in -S|-n) shift ;; -p) shift 2 ;; *) break ;; esac
        done
        if [[ "${1:-}" == "bash" && "${2:-}" == "-c" && "${3:-}" == install\ * ]]; then
          local -a install_args=()
          read -r -a install_args <<< "$3"
          command cp "${install_args[${#install_args[@]}-2]}" "${install_args[${#install_args[@]}-1]}"
          return
        fi
        "$@"
      }
      SUDO_READY=1
      SUDO_PW="sentinel-sudo-secret"
      SETUP_TARGET=local
      printf "%s\n" "EARLYOOM_ARGS=expected" | ctx_sudo_write "$2"
    ' _ "$SPARK" "$target" || status=$?
  content=$(cat "$target" 2>/dev/null || true)
  rm -rf "$tmp"

  [[ "$status" -eq 0 ]] &&
    [[ "$content" == "EARLYOOM_ARGS=expected" ]] &&
    [[ "$content" != *"sentinel-sudo-secret"* ]]
}

test_setup_check_reports_tailscale_funnel() {
  local tmp fake_bin output status tailscale_calls
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home"

  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_FUNNEL_EXIT=0 \
    FAKE_TAILSCALE_FUNNEL_STATUS='https://public.example.com (Funnel on)\n' \
    FAKE_TAILSCALE_FILE="${tmp}/tailscale.log" \
    "$SPARK" setup --check </dev/null 2>&1)
  status=$?
  set -e
  tailscale_calls=$(cat "${tmp}/tailscale.log" 2>/dev/null || echo "")
  rm -rf "$tmp"

  [[ "$status" -ne 0 ]] &&
    [[ "$output" == *"Tailscale Funnel is active; public internet exposure must be removed"* ]] &&
    [[ "$tailscale_calls" != *"funnel reset"* ]]
}

test_doctor_reports_tailscale_funnel() {
  local tmp fake_bin output
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_FUNNEL_EXIT=0 \
    FAKE_TAILSCALE_FUNNEL_STATUS='https://public.example.com (Funnel on)\n' \
    "$SPARK" doctor 2>&1)
  rm -rf "$tmp"

  [[ "$output" == *"Tailscale Funnel"* ]] && [[ "$output" == *"active public exposure"* ]]
}

test_doctor_reports_failed_systemd_sysctl() {
  local tmp fake_bin output
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_OS_OVERRIDE=Linux \
    FAKE_SYSTEMD_SYSCTL_FAILED=0 "$SPARK" doctor --verbose 2>&1 || true)
  rm -rf "$tmp"

  [[ "$output" == *"systemd-sysctl"* ]] &&
    [[ "$output" == *"failed"* ]]
}

test_doctor_rejects_swap_gated_earlyoom() {
  local tmp fake_bin output
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  printf 'EARLYOOM_ARGS="-m 5 -s 10"\n' > "${tmp}/earlyoom.conf"

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_OS_OVERRIDE=Linux \
    FAKE_EARLYOOM_ACTIVE=0 EARLYOOM_DEFAULT_FILE="${tmp}/earlyoom.conf" \
    "$SPARK" doctor --verbose 2>&1 || true)
  rm -rf "$tmp"

  [[ "$output" == *"early-OOM"* ]] &&
    [[ "$output" == *"unsafe config (-m 5% -s 10%)"* ]]
}

test_doctor_reports_unbounded_vllm_container() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output inspect
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  inspect='[{"Name":"/unsafe-vllm","State":{"Running":true},"Config":{"Image":"nvcr.io/nvidia/vllm:26.06-py3","Labels":{}},"Path":"vllm","Args":["serve","google/gemma"],"HostConfig":{"Memory":0}}]'

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_OS_OVERRIDE=Linux \
    FAKE_DOCKER_INFO_EXIT=0 FAKE_DOCKER_IDS=$'deadbeef\n' \
    FAKE_DOCKER_INSPECT_ALL_JSON="$inspect" "$SPARK" doctor --verbose 2>&1 || true)
  rm -rf "$tmp"

  [[ "$output" == *"vLLM cgroup limits"* ]] &&
    [[ "$output" == *"unsafe-vllm"* ]] &&
    [[ "$output" == *"unlimited"* ]]
}

test_tailscale_funnel_ignores_tailnet_only_services() {
  local tmp fake_bin
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_FUNNEL_EXIT=0 \
    FAKE_TAILSCALE_FUNNEL_STATUS='https://hermes.example.ts.net (tailnet only) (svc:hermes)\n' \
    bash -c 'source "$1"; ! tailscale_funnel_status_active' _ "$SPARK"
  rm -rf "$tmp"
}

# Metrics endpoint: fake sudo/systemd/curl/tailscale around the real CLI.
make_metrics_fake_bin() {
  local dir="$1"
  make_fake_bin "$dir"
  cat > "${dir}/sudo" <<'EOF'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >> "${FAKE_METRICS_LOG:?}"
exec "$@"
EOF
  cat > "${dir}/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${FAKE_METRICS_LOG:?}"
case "$*" in
  *is-active*) exit "${FAKE_METRICS_ACTIVE_EXIT:-0}" ;;
esac
exit 0
EOF
  cat > "${dir}/curl" <<'EOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "${FAKE_METRICS_LOG:?}"
exit "${FAKE_METRICS_HEALTH_EXIT:-0}"
EOF
  cat > "${dir}/tailscale" <<'EOF'
#!/usr/bin/env bash
printf 'tailscale %s\n' "$*" >> "${FAKE_METRICS_LOG:?}"
serve_json="${FAKE_METRICS_SERVE_JSON:-}"
[[ -n "$serve_json" ]] || serve_json='{}'
case "$*" in
  "status --json") printf '{"Self":{"DNSName":"gx10.test-tailnet.ts.net."}}\n' ;;
  status) exit 0 ;;
  "serve status --json") printf '%s\n' "$serve_json" ;;
  "funnel status") exit 1 ;;
esac
exit 0
EOF
  chmod +x "${dir}/sudo" "${dir}/systemctl" "${dir}/curl" "${dir}/tailscale"
}

metrics_run() {
  local tmp="$1"; shift
  HOME="${tmp}/home" PATH="${tmp}/bin:$PATH" SPARK_OS_OVERRIDE=Linux \
    SPARK_METRICS_UNIT_DIR="${tmp}/units" SPARK_METRICS_READY_ATTEMPTS=1 \
    FAKE_METRICS_LOG="${tmp}/calls.log" "$@"
}

METRICS_SERVE_OWNED='{"TCP":{"443":{"HTTPS":true}},"Web":{"gx10.test-tailnet.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:4000"},"/spark":{"Proxy":"http://127.0.0.1:8791"}}}}}'

test_metrics_start_installs_loopback_unit_and_publishes_serve_path() {
  local tmp out status unit calls script
  tmp=$(mktemp -d); mkdir -p "${tmp}/units"; make_metrics_fake_bin "${tmp}/bin"
  out=$(metrics_run "$tmp" "$SPARK" metrics start 2>&1); status=$?
  unit=$(cat "${tmp}/units/spark-metrics.service" 2>/dev/null || true)
  calls=$(cat "${tmp}/calls.log" 2>/dev/null || true)
  script="${tmp}/home/.config/spark/metrics/spark-metrics.py"
  cmp -s "$script" "${ROOT_DIR}/src/assets/spark-metrics.py" || status=1
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$unit" == *"-I ${script} --host 127.0.0.1 --port 8791 --spark /"* ]] &&
    [[ "$unit" == *"User=$(id -un)"* ]] &&
    [[ "$unit" == *"Restart=always"* ]] &&
    [[ "$unit" == *"WantedBy=multi-user.target"* ]] &&
    [[ "$calls" == *"systemctl enable spark-metrics.service"* ]] &&
    [[ "$calls" == *"systemctl restart spark-metrics.service"* ]] &&
    [[ "$calls" == *"curl --noproxy * -fsS --max-time 2 http://127.0.0.1:8791/spark/health"* ]] &&
    [[ "$calls" == *"tailscale serve --bg --https=443 --set-path /spark http://127.0.0.1:8791"* ]] &&
    ! grep -Eq '^tailscale funnel( [^s].*)?$' <<<"$calls" &&
    [[ "$out" == *"Published on the tailnet"* ]]
}

test_metrics_start_refuses_foreign_serve_path() {
  local tmp out status calls
  tmp=$(mktemp -d); mkdir -p "${tmp}/units"; make_metrics_fake_bin "${tmp}/bin"
  out=$(metrics_run "$tmp" env FAKE_METRICS_SERVE_JSON="${METRICS_SERVE_OWNED/8791/9999}" \
    "$SPARK" metrics start 2>&1); status=$?
  calls=$(cat "${tmp}/calls.log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"belongs to another service"* ]] &&
    [[ "$calls" != *"--set-path /spark http"* ]]
}

test_metrics_status_and_stop_touch_only_spark_path() {
  local tmp out status json calls stop_out
  tmp=$(mktemp -d); mkdir -p "${tmp}/units"; make_metrics_fake_bin "${tmp}/bin"
  metrics_run "$tmp" "$SPARK" metrics start --local >/dev/null 2>&1 || { rm -rf "$tmp"; return 1; }
  : > "${tmp}/calls.log"
  json=$(metrics_run "$tmp" env FAKE_METRICS_SERVE_JSON="$METRICS_SERVE_OWNED" "$SPARK" metrics status --json 2>&1); status=$?
  if out=$(metrics_run "$tmp" env FAKE_METRICS_HEALTH_EXIT=7 "$SPARK" metrics status 2>&1); then status=1; fi
  stop_out=$(metrics_run "$tmp" env FAKE_METRICS_SERVE_JSON="$METRICS_SERVE_OWNED" "$SPARK" metrics stop 2>&1) || status=1
  calls=$(cat "${tmp}/calls.log")
  [[ ! -e "${tmp}/units/spark-metrics.service" && ! -e "${tmp}/home/.config/spark/metrics/spark-metrics.py" ]] || status=1
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$(jq -c '[.installed,.active,.healthy,.script_current,.serve,.url]' <<<"$json")" == '[true,true,true,true,"published","https://gx10.test-tailnet.ts.net/spark/metrics"]' ]] &&
    [[ "$out" == *"(unreachable)"* ]] &&
    [[ "$calls" == *"tailscale serve --https=443 --set-path /spark off"* ]] &&
    ! grep -q '^tailscale serve --https=443 off' <<<"$calls" &&
    [[ "$calls" == *"systemctl disable --now spark-metrics.service"* ]] &&
    [[ "$stop_out" == *"removed from boot"* ]]
}

test_metrics_doctor_reports_unhealthy_service() {
  local tmp out
  tmp=$(mktemp -d); mkdir -p "${tmp}/units"; make_metrics_fake_bin "${tmp}/bin"
  metrics_run "$tmp" "$SPARK" metrics start --local >/dev/null 2>&1 || { rm -rf "$tmp"; return 1; }
  out=$(metrics_run "$tmp" env FAKE_METRICS_ACTIVE_EXIT=3 bash -c '
    source "$1"; DOCTOR_CATEGORIES=(); DOCTOR_LABELS=(); DOCTOR_RESULTS=(); DOCTOR_DETAILS=(); DOCTOR_ACTIONS=()
    doctor_checks_metrics
    for i in "${!DOCTOR_LABELS[@]}"; do printf "%s=%s\n" "${DOCTOR_LABELS[$i]}" "${DOCTOR_RESULTS[$i]}"; done
  ' _ "$SPARK" 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Metrics endpoint=fail"* ]] &&
    [[ "$out" == *"Metrics server version=ok"* ]] &&
    [[ "$out" == *"Metrics tailnet path=fail"* ]]
}

test_gateway_access_tolerates_only_spark_metrics_path() {
  local out root='{"Proxy":"http://127.0.0.1:4000"}' own='{"Proxy":"http://127.0.0.1:8791"}' other='{"Proxy":"http://127.0.0.1:9999"}'
  out=$(ROOT_H="$root" OWN_H="$own" OTHER_H="$other" bash -c '
    source "$1"
    check() { jq -nc --argjson h "$1" "{Web:{\"gx10.ts.net:443\":{Handlers:\$h}}}" | gateway_access_handlers_owned gx10.ts.net:443 >/dev/null && echo ok || echo refused; }
    check "{\"/\":$ROOT_H}"
    check "{\"/\":$ROOT_H,\"/spark\":$OWN_H}"
    check "{\"/spark\":$OWN_H}"
    check "{\"/\":$ROOT_H,\"/spark\":$OTHER_H}"
    check "{\"/\":$ROOT_H,\"/other\":$OWN_H}"
  ' _ "$SPARK" 2>&1)
  [[ "$out" == $'ok\nok\nok\nrefused\nrefused' ]]
}

test_doctor_json_quiet_and_exit_codes() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin json quiet_out json_status quiet_status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  set +e
  json=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" doctor --json 2>/dev/null)
  json_status=$?
  quiet_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" doctor --quiet 2>&1)
  quiet_status=$?
  set -e
  rm -rf "$tmp"
  [[ "$json_status" -ne 0 && "$quiet_status" -ne 0 && -z "$quiet_out" ]] &&
    printf '%s' "$json" | jq -e '
      .ok == false and .failed > 0 and .total == (.passed + .failed) and
      ([.areas[] | select(.name == "Runtime" and .failed > 0)] | length == 1) and
      ([.checks[] | select(.label == "Docker" and .state == "fail" and (.action | length > 0))] | length == 1)
    ' >/dev/null
}

test_invalid_port_fails_before_side_effects() {
  local output status
  set +e
  output=$("$SPARK" run Org/Model --port abc --dry-run 2>&1)
  status=$?
  set -e

  [[ "$status" -ne 0 ]] &&
    [[ "$output" == *"Invalid --port value"* ]]
}

test_dry_run_uses_json_profile_safely() {
  if ! command -v jq >/dev/null 2>&1; then
    printf "skip - jq not installed\n"
    return 0
  fi

  local tmp fake_bin model_dir marker output
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  marker="${tmp}/profile-executed"
  model_dir="${tmp}/home/.cache/huggingface/hub/models--Org--Model/snapshots/1"
  make_fake_bin "$fake_bin"
  mkdir -p "$model_dir"

  cat > "${model_dir}/config.json" <<EOF
{
  "model_type": "qwen3",
  "architectures": ["Qwen3ForCausalLM"],
  "max_position_embeddings": "1; touch ${marker}"
}
EOF

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Model --dry-run 2>&1)
  local status=$?
  local marker_missing=0
  [[ ! -e "$marker" ]] && marker_missing=1
  rm -rf "$tmp"

  [[ "$status" -eq 0 ]] &&
    [[ "$output" == *"docker run"* ]] &&
    [[ "$output" == *"--restart unless-stopped"* ]] &&
    [[ "$output" == *"--max-model-len 32768"* ]] &&
    [[ "$marker_missing" -eq 1 ]]
}

test_docker_run_failure_shows_error() {
  if ! command -v jq >/dev/null 2>&1; then
    printf "skip - jq not installed\n"
    return 0
  fi

  local tmp fake_bin model_dir output status
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  model_dir="${tmp}/home/.cache/huggingface/hub/models--Org--Model/snapshots/1"
  make_fake_bin "$fake_bin"
  mkdir -p "$model_dir"

  cat > "${model_dir}/config.json" <<'EOF'
{"model_type": "qwen3", "architectures": ["Qwen3ForCausalLM"], "max_position_embeddings": 4096}
EOF

  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_RUN_EXIT=1 \
    "$SPARK" run Org/Model 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [[ "$status" -ne 0 ]] &&
    [[ "$output" == *"docker run failed"* ]]
}

test_corrupt_profile_reports_error() {
  if ! command -v jq >/dev/null 2>&1; then
    printf "skip - jq not installed\n"
    return 0
  fi

  local tmp fake_bin output status
  tmp=$(mktemp -d)
  fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark/profiles"
  mkdir -p "${tmp}/home/.cache/huggingface/hub/models--Org--Model/snapshots/1"

  printf "not valid json{{{" > "${tmp}/home/.config/spark/profiles/Org--Model.json"

  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Model --dry-run 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [[ "$status" -ne 0 ]] &&
    [[ "$output" == *"Invalid profile JSON"* ]]
}

# Write a model snapshot with the given config.json contents; echoes HOME dir.
make_model() {
  local home="$1" ref="$2" config="$3"
  local revision="${4:-1}"
  case "$ref" in
    sakamakismile/Qwen3.8-27B-MTP-NVFP4) revision=6d98dc1f1d5259c9582794014b73852baf20f805 ;;
    nvidia/Gemma-4-26B-A4B-NVFP4) revision=$(jq -r '.defaults.target_model.revision' "${ROOT_DIR}/bundles/vllm/gemma4-dspark6-lookup/bundle.json") ;;
  esac
  local dir="${home}/.cache/huggingface/hub/models--${ref//\//--}/snapshots/${revision}"
  mkdir -p "$dir"
  printf '%s\n' "$config" > "${dir}/config.json"
}

# Shared config with known KV dims: KV at 128K = 2*48*4*128*2*131072/1024^3 = 12.0 GB,
# weights (nvfp4, 30B params) = 30e9*0.5/1024^3 = 14.0 GB.
KV_CONFIG='{ "model_type":"qwen3", "architectures":["Qwen3ForCausalLM"],
  "num_hidden_layers":48, "num_key_value_heads":4, "num_attention_heads":32,
  "head_dim":128, "hidden_size":2048, "max_position_embeddings":262144,
  "quantization_config":{"quant_method":"nvfp4"}, "num_parameters":30000000000 }'

hf_inspect_json() {
  local mtp="${1:-false}" kv_fp8="${2:-false}" ctx="${3:-null}" tools="${4:-false}" arch="${5:-dense}" quant="${6:-nvfp4}"
  local cmd="${7:-vllm serve Org/Test --load-format fastsafetensors}" image="${8:-}"
  jq -nc --argjson mtp "$mtp" --argjson kv "$kv_fp8" --argjson ctx "$ctx" --argjson tools "$tools" \
    --arg arch "$arch" --arg quant "$quant" --arg cmd "$cmd" --arg image "$image" '{
      model_id:"Org/Test", revision:"rev-test", tags:["vllm","blackwell"],
      card:{license:"test", recommended_runtime:"vllm", recommended_image:$image, recommended_command:$cmd, long_context:($ctx != null), recommended_context:$ctx, config_context:262144, kv_cache_fp8_recommended:$kv},
      features:{family:"qwen", architecture:$arch, quantization:$quant, has_mtp:$mtp, has_reasoning:true, supports_tools:$tools, is_multimodal:false, is_moe:($arch == "moe"), is_nvfp4:($quant == "nvfp4"), is_fp8:($quant == "fp8"), is_gguf:false},
      raw:{model_type:"qwen3", architectures:["Qwen3ForCausalLM"], quantization_config:{quant_method:$quant}}
    }'
}


test_alias_create_preserves_dash_prefixed_args() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(printf 'Org/Model\n0.65\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_ASSUME_INTERACTIVE=1 "$SPARK" alias create demo 2>&1)
  jq -e '.demo.kind == "guided" and .demo.run_args == ["--mem", "0.65"]' \
    "${tmp}/home/.config/spark/aliases.json" >/dev/null
  local ok=$?
  rm -rf "$tmp"
  [[ "$ok" == "0" && "$out" == *"Saved alias 'demo'"* ]]
}

test_alias_list_renders_aligned_sorted_table() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp aliases out empty expected
  tmp=$(mktemp -d)
  aliases="${tmp}/home/.config/spark/aliases.json"
  mkdir -p "$(dirname "$aliases")"
  printf '%s\n' '{
    "zeta":{"kind":"captured-vllm","backend":"vllm","model":"Org/LongerModel"},
    "alpha":{"kind":"guided","backend":"ollama","model":"qwen3:8b"}
  }' > "$aliases"

  out=$(HOME="${tmp}/home" "$SPARK" alias list)
  expected=$'  NAME   BACKEND  MODEL            SOURCE\n  -----  -------  ---------------  -------------\n  alpha  ollama   qwen3:8b         guided\n  zeta   vllm     Org/LongerModel  captured-vllm'
  printf '{}\n' > "$aliases"
  empty=$(HOME="${tmp}/home" "$SPARK" alias list)
  rm -rf "$tmp"

  [[ "$out" == "$expected" && "$out" != *$'\t'* && "$empty" == "  No aliases saved." ]]
}

test_alias_remove_accepts_multiple_names() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp aliases backup out missing_out duplicate_out status=0 ok=0
  tmp=$(mktemp -d)
  aliases="${tmp}/home/.config/spark/aliases.json"
  backup="${tmp}/home/.config/spark/aliases.backup.json"
  mkdir -p "$(dirname "$aliases")"
  printf '%s\n' '{
    "alpha":{"kind":"guided","backend":"vllm","model":"Org/Alpha","run_args":[]},
    "beta":{"kind":"guided","backend":"vllm","model":"Org/Beta","run_args":[]},
    "keep":{"kind":"guided","backend":"vllm","model":"Org/Keep","run_args":[]}
  }' > "$aliases"

  out=$(printf 'y\n' | HOME="${tmp}/home" "$SPARK" alias remove alpha beta)
  [[ "$out" == *"Remove 2 aliases (alpha, beta)?"* ]] || ok=1
  [[ "$out" == *"Removed 2 aliases: alpha, beta"* ]] || ok=1
  jq -e 'keys == ["keep"]' "$aliases" >/dev/null || ok=1
  jq -e '(.alpha.model == "Org/Alpha") and (.beta.model == "Org/Beta")' "$backup" >/dev/null || ok=1

  set +e
  missing_out=$(printf 'y\n' | HOME="${tmp}/home" "$SPARK" alias remove keep missing 2>&1)
  status=$?
  set -e
  [[ "$status" -ne 0 && "$missing_out" == *"Alias 'missing' does not exist"* ]] || ok=1
  jq -e 'keys == ["keep"]' "$aliases" >/dev/null || ok=1

  duplicate_out=$(printf 'y\n' | HOME="${tmp}/home" "$SPARK" alias remove keep keep)
  [[ "$duplicate_out" == *"Remove alias 'keep'?"* && "$duplicate_out" == *"Removed alias 'keep'"* ]] || ok=1
  jq -e 'keys == []' "$aliases" >/dev/null || ok=1

  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_alias_set_replaces_settings_and_keeps_rollback() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp aliases backup out same_out snapshot status ok=0
  local -a bad_args=()
  tmp=$(mktemp -d)
  aliases="${tmp}/home/.config/spark/aliases.json"
  backup="${tmp}/home/.config/spark/aliases.backup.json"
  mkdir -p "$(dirname "$aliases")"
  printf '%s\n' '{
    "guided":{"kind":"guided","backend":"vllm","model":"Org/Guided","run_args":["--mem","0.7","--tools"]},
    "bundled":{"kind":"bundle","backend":"vllm","model":"sakamakismile/Qwen3.8-27B-MTP-NVFP4",
      "bundle":"qwen38-dflash2-lookup","run_args":[],"options":{"lookup":true}},
    "captured":{"kind":"captured-vllm","backend":"vllm","model":"Org/Captured",
      "vllm_args":["vllm","serve","Org/Captured","--gpu-memory-utilization","0.65",
        "--max-model-len","4096","--kv-cache-dtype=bfloat16","--port","8000"]}
  }' > "$aliases"

  out=$(HOME="${tmp}/home" "$SPARK" alias set guided --mem 0.55 --max-len 65536)
  [[ "$out" == *"Updated alias 'guided'"* ]] || ok=1
  [[ "$out" == *"--mem"*"0.7 → 0.55"* && "$out" == *"--max-len"*"default → 65536"* ]] || ok=1
  jq -e '.guided.run_args == ["--tools","--mem","0.55","--max-len","65536"]' "$aliases" >/dev/null || ok=1
  jq -e '.guided.run_args == ["--mem","0.7","--tools"]' "$backup" >/dev/null || ok=1

  HOME="${tmp}/home" "$SPARK" alias set bundled --max-len 131072 >/dev/null || ok=1
  jq -e '
    .bundled.run_args == ["--max-len","131072"]
    and .bundled.options == {lookup:true}
    and .bundled.bundle == "qwen38-dflash2-lookup"
  ' "$aliases" >/dev/null || ok=1

  HOME="${tmp}/home" "$SPARK" alias set captured --mem 0.5 --kv-cache-dtype fp8 --max-num-seqs 2 >/dev/null || ok=1
  jq -e '.captured.vllm_args == ["vllm","serve","Org/Captured","--max-model-len","4096","--port","8000",
    "--gpu-memory-utilization","0.5","--kv-cache-dtype","fp8","--max-num-seqs","2"]' "$aliases" >/dev/null || ok=1

  HOME="${tmp}/home" "$SPARK" alias set captured --kv-cache-memory-bytes 12G \
    --max-num-batched-tokens=8192 --enforce-eager >/dev/null || ok=1
  jq -e '.captured.vllm_args[-5:] == ["--kv-cache-memory-bytes","12G","--max-num-batched-tokens","8192","--enforce-eager"]' \
    "$aliases" >/dev/null || ok=1
  out=$(HOME="${tmp}/home" "$SPARK" alias set captured --no-enforce-eager)
  [[ "$out" == *"--no-enforce-eager: on → default"* ]] || ok=1
  jq -e '(.captured.vllm_args | index("--enforce-eager")) == null' "$aliases" >/dev/null || ok=1

  HOME="${tmp}/home" "$SPARK" alias set guided --gpu-memory-utilization 0.6 --no-enforce-eager >/dev/null || ok=1
  HOME="${tmp}/home" "$SPARK" alias set guided --enforce-eager >/dev/null || ok=1
  jq -e '.guided.run_args == ["--tools","--max-len","65536","--mem","0.6","--enforce-eager"]' "$aliases" >/dev/null || ok=1

  snapshot=$(jq -S . "$aliases")
  while read -r -a bad_args; do
    set +e
    HOME="${tmp}/home" "$SPARK" alias set "${bad_args[@]}" >/dev/null 2>&1
    status=$?
    set -e
    [[ "$status" -ne 0 ]] || ok=1
  done <<'EOF'
captured --mem 1.5
captured --mem 0
captured --max-len 0
captured --max-num-seqs two
captured --kv-cache-dtype int8
captured --tools
captured --mem
captured --api-key secret
captured --hf-token=secret
captured --dry-run
captured positional
captured
missing --mem 0.5
EOF
  [[ "$(jq -S . "$aliases")" == "$snapshot" ]] || ok=1

  same_out=$(HOME="${tmp}/home" "$SPARK" alias set captured --mem 0.5)
  [[ "$same_out" == *"already uses these arguments"* ]] || ok=1

  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_alias_run_applies_one_off_settings_without_saving() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin aliases before out bundle_out run_args_label frozen_out status ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Captured" "$KV_CONFIG"
  make_model "${tmp}/home" "sakamakismile/Qwen3.8-27B-MTP-NVFP4" "$KV_CONFIG"
  aliases="${tmp}/home/.config/spark/aliases.json"
  mkdir -p "$(dirname "$aliases")"
  jq -n '{
    replay: {kind:"captured-vllm", backend:"vllm", model:"Org/Captured",
      image:"eugr/spark-vllm:latest", image_id:("sha256:" + ("a" * 64)),
      vllm_entrypoint:true, env:{},
      vllm_args:["vllm","serve","Org/Captured","--gpu-memory-utilization","0.65",
        "--max-model-len","4096","--port","8000"]},
    unified: {kind:"bundle", backend:"vllm", model:"sakamakismile/Qwen3.8-27B-MTP-NVFP4",
      bundle:"qwen38-dflash2-lookup", run_args:["--max-len","131072"], options:{lookup:true}}
  }' > "$aliases"
  before=$(jq -S . "$aliases")

  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    "$SPARK" run replay --mem 0.5 --max-len 8192 --kv-cache-memory-bytes 12G --max-num-batched-tokens 8192 \
    --dry-run </dev/null 2>&1) || ok=1
  [[ "$out" == *"One-off arguments for this run: --mem 0.5 --max-len 8192 --kv-cache-memory-bytes 12G --max-num-batched-tokens 8192 (alias 'replay' unchanged)"* ]] || ok=1
  [[ "$out" == *"--kv-cache-memory-bytes 12G --max-num-batched-tokens 8192"* ]] || ok=1
  [[ "$out" == *"--gpu-memory-utilization 0.5"* && "$out" == *"--max-model-len 8192"* ]] || ok=1
  [[ "$out" != *"--gpu-memory-utilization 0.65"* && "$out" != *"--max-model-len 4096"* ]] || ok=1

  bundle_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    "$SPARK" run unified --max-len 32768 --max-num-batched-tokens 8192 --dry-run </dev/null 2>&1) || ok=1
  [[ "$bundle_out" == *"--max-model-len 32768"* && "$bundle_out" != *"--max-model-len 131072"* ]] || ok=1
  run_args_label=$(printf '%s\n' "$bundle_out" | grep -o 'spark\.bundle\.run_args=[^ ]*' | head -1)
  [[ "$run_args_label" == *32768* && "$run_args_label" != *131072* && "$run_args_label" == *8192* ]] || ok=1
  [[ "$bundle_out" == *"--max-num-batched-tokens 8192"* ]] || ok=1

  set +e
  frozen_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    "$SPARK" run replay --tools --dry-run </dev/null 2>&1)
  status=$?
  set -e
  [[ "$status" -ne 0 && "$frozen_out" == *"Alias launch policy is fixed"* ]] || ok=1
  set +e
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    "$SPARK" run replay --mem 2 --dry-run </dev/null >/dev/null 2>&1
  status=$?
  set -e
  [[ "$status" -ne 0 ]] || ok=1

  [[ "$(jq -S . "$aliases")" == "$before" ]] || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_alias_capture_replays_image_env_and_operational_overrides() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin inspect managed out stop_file run_file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Captured" "$KV_CONFIG"
  managed=$'spark-vllm-captured\tOrg/Captured\t8000\t78\t14\t24\n'
  inspect=$(jq -nc '[{
    State:{Running:true}, Path:"vllm",
    Args:["serve","Org/Captured","--gpu-memory-utilization","0.65","--max-model-len","4096","--max-num-seqs","2","--port","8000","--port=9000"],
    Config:{
      Entrypoint:["vllm","serve"],
      Cmd:["Org/Captured","--gpu-memory-utilization","0.65","--max-model-len","4096","--max-num-seqs","2","--port","8000","--port=9000"],
      Image:"eugr/spark-vllm:latest",
      Env:["VLLM_MARLIN_USE_ATOMIC_ADD=1","HF_TOKEN=must-not-be-captured","AWS_SECRET_ACCESS_KEY=must-not-be-captured"]
    },
    Image:("sha256:" + ("a" * 64))
  }]')

  printf '1\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 \
    FAKE_MANAGED="$managed" FAKE_CONTAINER_INSPECT_JSON="$inspect" \
    "$SPARK" alias capture replay >/dev/null 2>&1
  jq -e '
    .replay.image == "eugr/spark-vllm:latest"
    and .replay.image_id == ("sha256:" + ("a" * 64))
    and .replay.vllm_entrypoint == true
    and .replay.vllm_args[0:3] == ["vllm","serve","Org/Captured"]
    and .replay.env == {VLLM_MARLIN_USE_ATOMIC_ADD:"1"}
  ' "${tmp}/home/.config/spark/aliases.json" >/dev/null

  stop_file="${tmp}/docker-stop"; run_file="${tmp}/docker-run"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_VLLM_IMAGE="other/should-not-win:latest" FAKE_MANAGED="$managed" \
    FAKE_DOCKER_STOP_FILE="$stop_file" FAKE_DOCKER_ARGS_FILE="$run_file" \
    "$SPARK" run replay --force --port 8001 --explain </dev/null 2>&1)
  local ok=0
  [[ "$out" == *"image=eugr/spark-vllm:latest"* ]] || ok=1
  [[ "$out" == *"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa Org/Captured"* ]] || ok=1
  [[ "$out" != *"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa vllm serve"* ]] || ok=1
  [[ "$out" == *"VLLM_MARLIN_USE_ATOMIC_ADD=1"* ]] || ok=1
  [[ "$out" == *"--port 8001"* && "$out" != *"--port 8000"* && "$out" != *"--port=9000"* ]] || ok=1
  [[ "$out" == *"--label spark.managed=1"* ]] || ok=1
  [[ "$out" == *"--restart unless-stopped"* ]] || ok=1
  [[ "$out" == *"--memory "* && "$out" == *"--memory-swap "* ]] || ok=1
  [[ "$out" == *"--network host"* && "$out" == *"--ipc=host"* ]] || ok=1
  [[ ! -s "$stop_file" && ! -s "$run_file" ]] || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_vllm_launch_paths_are_centralized() {
  local runtime dashboard docker_builds
  runtime="${ROOT_DIR}/src/commands/10_runtime.sh"
  dashboard="${ROOT_DIR}/src/commands/20_dashboard.sh"
  docker_builds=$(grep -c 'docker_cmd=(docker run -d' "$runtime")

  [[ "$docker_builds" -eq 1 ]] &&
    grep -A320 '^run_backend_vllm()' "$runtime" | grep -q 'build_launch' &&
    grep -A80 '^cmd_alias_run()' "$runtime" | grep -q 'run_backend_vllm' &&
    ! grep -q 'docker run' "$dashboard"
}

test_alias_capture_rejects_secret_flags() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin inspect managed out status=0 aliases
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  managed=$'spark-vllm-secret\tOrg/Secret\t8000\t10\t5\t5\n'
  inspect=$(jq -nc '[{
    State:{Running:true}, Path:"vllm", Args:["serve","Org/Secret","--api-key","topsecret"],
    Config:{Entrypoint:["vllm","serve"], Cmd:["Org/Secret","--api-key","topsecret"], Image:"eugr/spark-vllm:latest", Env:[]},
    Image:("sha256:" + ("b" * 64))
  }]')
  out=$(printf '1\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 \
    FAKE_MANAGED="$managed" FAKE_CONTAINER_INSPECT_JSON="$inspect" \
    "$SPARK" alias capture unsafe 2>&1) || status=$?
  aliases="${tmp}/home/.config/spark/aliases.json"
  local ok=0
  [[ "$status" -ne 0 && "$out" != *"topsecret"* ]] || ok=1
  [[ ! -f "$aliases" ]] || ! grep -Eq 'topsecret|api-key' "$aliases" || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_alias_backend_mismatch_fails_closed() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  printf '%s\n' '{"cross":{"kind":"guided","backend":"vllm","model":"Org/Model","run_args":[]}}' \
    > "${tmp}/home/.config/spark/aliases.json"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama \
    "$SPARK" run cross --dry-run </dev/null 2>&1) || status=$?
  rm -rf "$tmp"
  [[ "$status" -ne 0 && "$out" == *"targets vllm; this machine uses ollama"* ]]
}


make_prepared_bundle() {
  local directory="$1"
  mkdir -p "$directory"
  cat > "$directory/bundle.json" <<'EOF'
{"schema_version":2,"name":"prepared-test","description":"Test image-owned model preparation",
"defaults":{"target_model":{"id":"Org/Prepared","revision":"abcdef1"},"speculative_tokens":3,
"vllm_args":["vllm","serve","Org/Prepared","--revision","abcdef1","--gpu-memory-utilization","0.1","--max-model-len","4096","--max-num-seqs","1","--served-model-name","Org/Prepared","--speculative-config","{\"method\":\"mtp\",\"num_speculative_tokens\":3}"]},
"model_source":{"type":"prepared","path":"model"},"initializer":{"command":["python3","/initialize.py"],"version":"one","memory_gb":1},
"runtime":{"env":{"VLLM_EXTRA_DIR":"{artifact_dir}/extra"}},"resources":{"kv_estimator":"engine","weights_gb":1},"options":{},"patches":[]}
EOF
  printf 'FROM example/runtime:1\n' > "$directory/Dockerfile"
  printf 'Fixture\n' > "$directory/README.md"
}

test_systemone_bundle_launch_uses_custom_runtime() {
  local tmp fake_bin out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  make_model "$tmp/home" alpha-x-ai/clef-flash-NVFP4 "$KV_CONFIG" e676d8e6e14f5ee74830d33fa1fad643d8f53acf
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    "$SPARK" run clef-flash-nvfp4 --dry-run --port 8007 --max-len 4096 2>&1) || status=1
  [[ "$out" == *'spark.api=systemone'* && "$out" == *'--entrypoint python3'* &&
    "$out" == *'/opt/spark/serve_systemone.py alpha-x-ai/clef-flash-NVFP4'* &&
    "$out" == *'--max-model-len 4096'* && "$out" == *'--port 8007'* &&
    "$out" == *'--host 127.0.0.1'* && "$out" == *'--kv-cache-memory-bytes 1610612736'* ]] || status=1
  [[ "$out" != *'vllm serve alpha-x-ai/clef-flash-NVFP4'* ]] || status=1
  [[ "$status" == 0 ]] || printf '%s\n' "$out" >&2
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_systemone_bundle_cannot_replace_chat_main() {
  local tmp fake_bin out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  printf '{"enabled":true,"main":{"provider":"vllm","model":"Org/Chat"}}' > "$tmp/home/.config/spark/gateway.json"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_DOCKER_BUILD_FILE="$tmp/build.calls" \
    "$SPARK" run clef-flash-nvfp4 --main 2>&1) || status=$?
  [[ "$status" != 0 && "$out" == *'System One models cannot be the chat main model'* && ! -s "$tmp/build.calls" ]] || status=0
  jq -e '.main.model=="Org/Chat"' "$tmp/home/.config/spark/gateway.json" >/dev/null || status=0
  rm -rf "$tmp"; [[ "$status" != 0 ]]
}

# --- The OCR model runs beside the chat model ---

OCR_REVISION=7ce6ff8e4aac449e61f6086641912161b09216ae
CHAT_ROW='spark-vllm-chat\torg/Chat\t8000\t40\t30\t10\tchat\n'
OCR_ROW='spark-vllm-ocr\tPaddlePaddle/PaddleOCR-VL-1.8\t8001\t12.1\t1.8\t3\tocr\n'

# make_fake_bin, plus the API label of the OCR container.
make_ocr_fake_bin() {
  make_fake_bin "$1"
  mv "$1/docker" "$1/docker-base"
  cat > "$1/docker" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == inspect && "$*" == *'"spark.api"'* ]]; then
  [[ "${*: -1}" != spark-vllm-ocr ]] || printf 'ocr\n'
  exit 0
fi
exec "${0%/*}/docker-base" "$@"
SH
  chmod +x "$1/docker"
}

ocr_gateway_config() {
  jq -n --arg main "$2" '{enabled:true, port:4000, main:{provider:"vllm", model:$main},
    providers:{vllm:{enabled:true, port:8000}}}' > "$1/.config/spark/gateway.json"
}

# The api_base LiteLLM publishes for a model name.
yaml_api_base() {
  awk -v want="\"$2\"" '
    /model_name:/ { found=index($0, "model_name: " want) }
    found && /api_base:/ { gsub(/"/, "", $2); print $2; exit }' "$1"
}

test_ocr_bundle_launches_pinned_and_restarts_with_docker() {
  local tmp fake_bin out launch status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  make_model "$tmp/home" PaddlePaddle/PaddleOCR-VL-1.8 "$KV_CONFIG" "$OCR_REVISION"
  ocr_gateway_config "$tmp/home" org/Chat
  HOME="$tmp/home" "$SPARK" bundle validate "$ROOT_DIR/bundles/vllm/paddleocr-vl" >/dev/null 2>&1 || status=1
  # A foreign container publishes 8000 and a foreign process listens on 8001.
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_NAMES='spark-litellm\n' \
    FAKE_DOCKER_PORTS='0.0.0.0:8000->8000/tcp, [::]:8000->8000/tcp\n' \
    FAKE_SS_LISTEN='LISTEN 0 4096 0.0.0.0:8001 0.0.0.0:*\n' FAKE_DOCKER_ENTRYPOINT_JSON='[]' FAKE_DOCKER_ARGS_FILE="$tmp/runs" \
    "$SPARK" run paddleocr-vl --name ocr </dev/null 2>&1) || status=1
  launch=$(grep -- '--name spark-vllm-ocr ' "$tmp/runs") || status=1
  [[ "$launch" == *'--restart unless-stopped'* && "$launch" == *'spark.api=ocr'* &&
    "$launch" == *'spark.instance=ocr '* && "$launch" == *'HF_HUB_OFFLINE=1'* &&
    "$launch" == *"vllm serve PaddlePaddle/PaddleOCR-VL-1.8 --revision $OCR_REVISION"* &&
    "$launch" == *'--kv-cache-memory-bytes 3G'* && "$launch" == *'--port 8002'* &&
    "$launch" == *'spark.port=8002'* ]] || status=1
  [[ "$launch" != *'--trust-remote-code'* ]] || status=1
  [[ "$(yaml_api_base "$tmp/home/.config/spark/litellm_config.yaml" vllm/ocr)" == http://localhost:8002/v1 ]] || status=1
  [[ "$status" == 0 ]] || printf '%s\n%s\n' "$out" "$launch" >&2
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_ocr_relaunch_on_another_port_moves_only_its_route() {
  local tmp fake_bin out yaml port status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  make_model "$tmp/home" PaddlePaddle/PaddleOCR-VL-1.8 "$KV_CONFIG" "$OCR_REVISION"
  ocr_gateway_config "$tmp/home" org/Chat
  yaml="$tmp/home/.config/spark/litellm_config.yaml"
  for port in 8001 8005; do
    out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_NAMES='spark-litellm\n' \
      FAKE_MANAGED="$CHAT_ROW" "$SPARK" run paddleocr-vl --name ocr --force --port "$port" </dev/null 2>&1) || status=1
    [[ "$(yaml_api_base "$yaml" vllm/ocr)" == "http://localhost:${port}/v1" &&
      "$(yaml_api_base "$yaml" main)" == http://localhost:8000/v1 &&
      "$(yaml_api_base "$yaml" vllm/org/Chat)" == http://localhost:8000/v1 ]] || status=1
  done
  jq -e '.main.model=="org/Chat"' "$tmp/home/.config/spark/gateway.json" >/dev/null || status=1
  [[ "$status" == 0 ]] || { printf '%s\n' "$out" >&2; cat "$yaml" >&2; }
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_ocr_is_refused_as_main_before_any_change() {
  local tmp fake_bin out rc target status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  make_model "$tmp/home" PaddlePaddle/PaddleOCR-VL-1.8 "$KV_CONFIG" "$OCR_REVISION"
  ocr_gateway_config "$tmp/home" org/Chat
  printf '%s\n' '{"scan":{"kind":"bundle","backend":"vllm","model":"PaddlePaddle/PaddleOCR-VL-1.8","bundle":"paddleocr-vl","run_args":[],"options":{}}}' \
    > "$tmp/home/.config/spark/aliases.json"
  for target in 'paddleocr-vl' 'paddleocr-vl --name ocr' 'PaddlePaddle/PaddleOCR-VL-1.8' \
      'PaddlePaddle/PaddleOCR-VL-1.8 --name scan' 'org/Other --name ocr' scan; do
    rc=0
    # shellcheck disable=SC2086 # Each target is a reference plus optional flags.
    out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_MANAGED="$CHAT_ROW$OCR_ROW" \
      FAKE_DOCKER_BUILD_FILE="$tmp/changes" FAKE_DOCKER_STOP_FILE="$tmp/changes" FAKE_DOCKER_ARGS_FILE="$tmp/changes" \
      "$SPARK" run $target --main </dev/null 2>&1) || rc=$?
    [[ "$rc" != 0 && "$out" == *'OCR models cannot be the chat main model'* && ! -s "$tmp/changes" ]] ||
      { status=1; printf '%s: %s\n' "$target" "$out" >&2; }
  done
  # The single writer of main refuses it too, by instance, model id or container label.
  for target in ocr PaddlePaddle/PaddleOCR-VL-1.8 spark-ocr-model; do
    HOME="$tmp/home" PATH="$fake_bin:$PATH" \
      FAKE_MANAGED="$CHAT_ROW"'spark-vllm-ocr\tspark-ocr-model\t8001\t12.1\t1.8\t3\tpapers\n' \
      bash -c 'source "$1"; gateway_set_main_model vllm "$2"' _ "$SPARK" "$target" >/dev/null 2>&1 && status=1
  done
  jq -e '.main.model=="org/Chat"' "$tmp/home/.config/spark/gateway.json" >/dev/null || status=1
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_ocr_stale_main_is_never_published_nor_stopped() {
  local tmp fake_bin out stale yaml status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  yaml="$tmp/home/.config/spark/litellm_config.yaml"
  for stale in ocr PaddlePaddle/PaddleOCR-VL-1.8; do
    ocr_gateway_config "$tmp/home" "$stale"
    HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_MANAGED="$OCR_ROW$CHAT_ROW" "$SPARK" gateway start >/dev/null 2>&1 || true
    grep -q 'model_name: "vllm/ocr"' "$yaml" && ! grep -q 'model_name: "main"' "$yaml" || status=1
    # Choosing a chat model overwrites the stale main and leaves the OCR running.
    out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_NAMES='spark-litellm\n' \
      FAKE_DOCKER_IMAGE='nvcr.io/nvidia/vllm:26.04-py3' FAKE_MANAGED="$OCR_ROW" FAKE_DOCKER_STOP_FILE="$tmp/stops" \
      "$SPARK" run Qwen/Qwen3-30B --main </dev/null 2>&1) && status=1
    [[ "$out" == *'not found in HF cache'* ]] || status=1
    make_model "$tmp/home" Qwen/Qwen3-30B "$KV_CONFIG"
    out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_NAMES='spark-litellm\n' \
      FAKE_DOCKER_IMAGE='nvcr.io/nvidia/vllm:26.04-py3' FAKE_MANAGED="$OCR_ROW" FAKE_DOCKER_STOP_FILE="$tmp/stops" \
      "$SPARK" run Qwen/Qwen3-30B --main </dev/null 2>&1) || status=1
    [[ "$(yaml_api_base "$yaml" main)" == http://localhost:8000/v1 ]] || status=1
    ! grep -q 'spark-vllm-ocr' "$tmp/stops" || status=1
    rm -rf "$tmp/home/.config/spark/test-launched-models.tsv" "$tmp/home/.cache"
  done
  [[ "$status" == 0 ]] || { printf '%s\n' "$out" >&2; cat "$yaml" >&2; }
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_ocr_alias_capture_replays_its_bundle() {
  local tmp fake_bin inspect definition out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  make_model "$tmp/home" PaddlePaddle/PaddleOCR-VL-1.8 "$KV_CONFIG" "$OCR_REVISION"
  # The bundle image has no entrypoint: Docker runs the vllm command itself.
  inspect=$(jq -c --arg model PaddlePaddle/PaddleOCR-VL-1.8 '
    (.defaults.vllm_args + ["--port","8001"]) as $cmd |
    [{State:{Running:true},Path:$cmd[0],Args:$cmd[1:],Image:("sha256:"+("a"*64)),
      Config:{Entrypoint:null,Cmd:$cmd,Labels:{"spark.api":"ocr","spark.model":$model,
        "spark.model.load_path":$model,"spark.bundle.name":"paddleocr-vl"}}}]' \
    "$ROOT_DIR/bundles/vllm/paddleocr-vl/bundle.json")
  definition=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_CONTAINER_INSPECT_JSON="$inspect" \
    bash -c 'source "$1"; alias_capture_definition spark-vllm-ocr PaddlePaddle/PaddleOCR-VL-1.8' _ "$SPARK") || status=1
  jq -e '.kind=="bundle" and .bundle=="paddleocr-vl"' <<<"$definition" >/dev/null || status=1
  jq -n --argjson d "$definition" '{scan:$d}' > "$tmp/home/.config/spark/aliases.json"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_ENTRYPOINT_JSON='[]' \
    FAKE_MANAGED="$CHAT_ROW$OCR_ROW" "$SPARK" run scan --dry-run </dev/null 2>&1) || status=1
  [[ "$out" == *'--name spark-vllm-scan '* && "$out" == *'spark.api=ocr'* && "$out" == *'HF_HUB_OFFLINE=1'* &&
    "$out" == *'--kv-cache-memory-bytes 3G'* && "$out" == *"--revision $OCR_REVISION"* &&
    "$out" == *'--port 8002'* && "$out" != *'--trust-remote-code'* ]] || status=1
  [[ "$status" == 0 ]] || printf '%s\n%s\n' "$definition" "$out" >&2
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_ocr_without_its_bundle_is_not_a_chat_model() {
  local tmp fake_bin out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  make_model "$tmp/home" PaddlePaddle/PaddleOCR-VL-1.8 "$KV_CONFIG"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE='nvcr.io/nvidia/vllm:26.04-py3' \
    "$SPARK" run PaddlePaddle/PaddleOCR-VL-1.8 --dry-run </dev/null 2>&1) || status=1
  [[ "$out" == *'spark.api=ocr'* ]] || status=1
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_ocr_instance_name_is_reserved() {
  local tmp fake_bin out rc=0 status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  make_model "$tmp/home" Qwen/Qwen3-30B "$KV_CONFIG"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_ARGS_FILE="$tmp/launch" \
    "$SPARK" run Qwen/Qwen3-30B --name ocr </dev/null 2>&1) || rc=$?
  [[ "$rc" != 0 && "$out" == *"'ocr' is reserved for the OCR model"* && ! -s "$tmp/launch" ]] ||
    { status=1; printf '%s\n' "$out" >&2; }
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_ocr_reservation_counts_for_the_chat_model() {
  local tmp fake_bin out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  make_model "$tmp/home" Qwen/Qwen3-30B "$KV_CONFIG"
  # 41 GB needed, 38 GB budget: fits only with a smaller context beside the OCR.
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=45 FAKE_DOCKER_IMAGE='nvcr.io/nvidia/vllm:26.04-py3' \
    FAKE_MANAGED="$OCR_ROW" "$SPARK" run Qwen/Qwen3-30B --dry-run </dev/null 2>&1) || status=1
  [[ "$out" == *'Using max context that fits now'* && "$out" == *'12.1 reserved by models'* && "$out" == *'--port 8000'* ]] || status=1
  [[ "$status" == 0 ]] || printf '%s\n' "$out" >&2
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_port_in_use_sees_foreign_containers_and_listeners() {
  local tmp fake_bin out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  busy_ports() {
    HOME="$tmp/home" PATH="$fake_bin:$PATH" bash -c 'source "$1"; shift
      for port in "$@"; do ! port_in_use "$port" || printf "%s " "$port"; done' _ "$SPARK" "$@"
  }
  export FAKE_SS_LISTEN='LISTEN 0 4096 [::]:7000 [::]:*\nLISTEN 0 4096 *:7001 *:*\n'
  export FAKE_DOCKER_PORTS='0.0.0.0:8001-8003->9001-9003/tcp, [::]:8001-8003->9001-9003/tcp\n:::8010->8000/tcp\n127.0.0.1:8020->80/tcp, 443/tcp\n0.0.0.0:8030->53/udp\n6379/tcp\n\n'
  out=$(busy_ports 700 7000 7001 7002 8000 8001 8002 8003 8004 8010 8020 8030 80 443 6379 9001 10) || status=1
  [[ "$out" == '7000 7001 8001 8002 8003 8010 8020 ' ]] || status=1
  # A long listing with the match first: an early exit would hide the busy port.
  cat > "$fake_bin/ss" <<'SH'
#!/usr/bin/env bash
awk 'BEGIN { for (i = 0; i < 60000; i++) print "LISTEN 0 4096 0.0.0.0:" (i ? 20000 + i : 8001) " 0.0.0.0:*" }'
SH
  [[ "$(FAKE_DOCKER_PORTS='' busy_ports 8001 8002)" == '8001 ' ]] || status=1
  unset -f busy_ports; unset FAKE_SS_LISTEN FAKE_DOCKER_PORTS
  [[ "$status" == 0 ]] || printf '%s\n' "$out" >&2
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_port_held_outside_spark_is_never_launched_on() {
  local tmp fake_bin out rc=0 status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  make_model "$tmp/home" "$INSTANCE_MODEL" "$KV_CONFIG"
  jq -n --arg model "$INSTANCE_MODEL" '{pinned: {kind:"captured-vllm", backend:"vllm", model:$model,
    image:"eugr/spark-vllm:latest", image_id:("sha256:" + ("a" * 64)), vllm_entrypoint:true, env:{},
    vllm_args:["vllm","serve",$model,"--gpu-memory-utilization","0.2","--max-model-len","4096","--port","8001"]}}' \
    > "$tmp/home/.config/spark/aliases.json"
  port_run() {
    HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE='nvcr.io/nvidia/vllm:26.04-py3' \
      FAKE_SS_LISTEN='LISTEN 0 4096 0.0.0.0:8001 0.0.0.0:*\n' FAKE_DOCKER_ARGS_FILE="$tmp/runs" \
      "$SPARK" run "$@" </dev/null 2>&1
  }
  # An explicit port is a demand: refuse it, or only warn in a dry run.
  out=$(port_run "$INSTANCE_MODEL" --port 8001 --no-wait) || rc=$?
  [[ "$rc" != 0 && "$out" == *'Port 8001 is already used by a process or container outside Spark'* && ! -s "$tmp/runs" ]] || status=1
  out=$(port_run "$INSTANCE_MODEL" --port 8001 --dry-run) || status=1
  [[ "$out" == *'Port 8001 is currently used'* && "$out" == *'--port 8001'* ]] || status=1
  # A stored port is a preference: move to the next free one.
  out=$(port_run pinned --no-wait) || status=1
  [[ "$out" == *'Port 8001 is used by a process or container outside Spark; using port 8002'* ]] || status=1
  grep -q -- '--port 8002' "$tmp/runs" || status=1
  # So is the port of a main model restored by a rollback, captured or from a bundle.
  rm -f "$tmp/home/.config/spark/test-launched-models.tsv"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_SS_LISTEN='LISTEN 0 4096 0.0.0.0:8001 0.0.0.0:*\n' \
    FAKE_DOCKER_ARGS_FILE="$tmp/rollback" bash -c 'source "$1"; gateway_save_config() { :; }
      rollback_main_vllm "$(alias_definition pinned)" "$2" "{}" 0
      vllm_passthrough_args=(--flag-of-the-failed-model)
      rollback_main_vllm "$(alias_definition pinned)" "$2" "{}" 0
      cmd_run() { printf "bundle port soft=%s\n" "$RUN_ALIAS_PORT_SOFT"; }
      rollback_main_vllm "{\"kind\":\"bundle\",\"bundle\":\"paddleocr-vl\",\"run_args\":[]}" "$2" "{}" 0
    ' _ "$SPARK" "$INSTANCE_MODEL" </dev/null 2>&1) || status=1
  [[ "$out" == *'using port 8002'* && "$out" == *'bundle port soft=1'* ]] || status=1
  [[ "$(grep -c '^run .*--port 800[23] ' "$tmp/rollback")" == 2 ]] && ! grep -q 'flag-of-the-failed-model' "$tmp/rollback" || status=1
  # The listener on 8001 is now the instance being replaced: keep its port.
  rm -f "$tmp/home/.config/spark/test-launched-models.tsv"; : > "$tmp/runs"
  out=$(FAKE_MANAGED='spark-vllm-pinned\tQwen/Qwen3.5-9B\t8001\t10\t5\t5\tpinned\n' port_run pinned --force --port 8001 --no-wait) || status=1
  grep -q -- '--port 8001' "$tmp/runs" || status=1
  unset -f port_run
  [[ "$status" == 0 ]] || { printf '%s\n' "$out" >&2; cat "$tmp/runs" >&2; }
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_stop_and_logs_without_argument_skip_the_ocr() {
  local tmp fake_bin out command status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  default_run() {
    local managed="$1"; shift
    : > "$tmp/calls"
    HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_MANAGED="$managed" \
      FAKE_NAMES='spark-vllm-chat\nspark-vllm-ocr\nspark-vllm-b\n' \
      FAKE_DOCKER_STOP_FILE="$tmp/calls" FAKE_DOCKER_LOGS=log-line FAKE_DOCKER_LOGS_FILE="$tmp/calls" "$SPARK" "$@" 2>&1
  }
  out=$(default_run "$OCR_ROW$CHAT_ROW" stop) || status=1
  grep -q '^stop spark-vllm-chat$' "$tmp/calls" && ! grep -q 'spark-vllm-ocr' "$tmp/calls" || status=1
  out=$(default_run "$OCR_ROW$CHAT_ROW" logs) || status=1
  grep -q '^logs spark-vllm-chat$' "$tmp/calls" || status=1
  # Only the OCR: explain, act on nothing, succeed.
  for command in stop logs; do
    out=$(default_run "$OCR_ROW" "$command") || status=1
    [[ "$out" == *"Only the OCR model is running. Name it explicitly: spark ${command} ocr"* && ! -s "$tmp/calls" ]] || status=1
  done
  # Several chat models stay ambiguous, and the OCR is not one of the choices.
  for command in stop logs; do
    out=$(default_run "$OCR_ROW$TWO_MODELS" "$command") && status=1
    [[ "$out" == *'Multiple models running'* && "$out" != *'spark-vllm-ocr'* && ! -s "$tmp/calls" ]] || status=1
  done
  out=$(default_run "$OCR_ROW$CHAT_ROW" stop ocr) || status=1
  grep -q '^stop spark-vllm-ocr$' "$tmp/calls" && ! grep -q 'spark-vllm-chat' "$tmp/calls" || status=1
  for command in 'stop --all' down; do
    # shellcheck disable=SC2086 # A command plus its flag.
    out=$(default_run "$OCR_ROW$CHAT_ROW" $command) || status=1
    grep -q '^stop spark-vllm-ocr$' "$tmp/calls" && grep -q '^stop spark-vllm-chat$' "$tmp/calls" || status=1
  done
  unset -f default_run
  [[ "$status" == 0 ]] || { printf '%s\n' "$out" >&2; cat "$tmp/calls" >&2; }
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_status_ocr_alone_is_listed_but_not_operational() {
  local tmp fake_bin json out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  ocr_gateway_config "$tmp/home" org/Chat
  ocr_status() {
    HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_INFO_EXIT=0 \
      FAKE_NAMES='spark-litellm\n' FAKE_LITELLM_MODELS='{"data":[{"id":"vllm/ocr"},{"id":"vllm/org/Chat"}]}' \
      FAKE_MANAGED="$1" "$SPARK" status ${2+"$2"} 2>/dev/null
  }
  json=$(ocr_status "$OCR_ROW" --json) && status=1
  jq -e '.ok==false and (.models | length==1) and (.models[0] | .api=="ocr" and .state=="ready" and .instance=="ocr" and
    .gateway_model=="vllm/ocr" and .gateway_routed==true and .endpoint=="http://localhost:8001/v1")' <<<"$json" >/dev/null || status=1
  json=$(ocr_status "$OCR_ROW$CHAT_ROW" --json) || status=1
  jq -e '.ok==true and ([.models[].api] | sort)==["chat","ocr"]' <<<"$json" >/dev/null || status=1
  out=$(ocr_status "$OCR_ROW") || true
  [[ "$out" == *'model vllm/ocr · routed'* ]] || status=1
  unset -f ocr_status
  [[ "$status" == 0 ]] || printf '%s\n%s\n' "$json" "$out" >&2
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_dashboard_ocr_alone_still_suggests_a_chat_model() {
  local tmp fake_bin html out managed expected status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  ocr_gateway_config "$tmp/home" org/Chat
  for managed in "$OCR_ROW" "$OCR_ROW$CHAT_ROW"; do
    expected=0; [[ "$managed" != "$OCR_ROW" ]] || expected=1
    HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_NAMES='spark-litellm\n' \
      FAKE_MANAGED="$managed" "$SPARK" dashboard --once >/dev/null 2>&1 || status=1
    html=$(cat "$tmp/home/.config/spark/dashboard/index.html")
    out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_NAMES='spark-litellm\n' \
      FAKE_MANAGED="$managed" "$SPARK" dashboard --terminal --no-clear 2>&1) || status=1
    [[ "$html" == *'PaddlePaddle/PaddleOCR-VL-1.8'* ]] || status=1
    [[ "$(grep -c 'Start model' <<<"$html")" == "$expected" ]] || status=1
    [[ "$(grep -c 'Run spark models recommend' <<<"$out")" == "$expected" ]] || status=1
  done
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_benchmark_never_selects_the_ocr() {
  local tmp fake_bin out ref status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_ocr_fake_bin "$fake_bin"
  ocr_benchmark() {
    HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_MANAGED="$1" "$SPARK" benchmark --dry-run ${2+--model "$2"} </dev/null 2>&1
  }
  # Beside the OCR there is still one model to choose, so nothing is asked.
  out=$(ocr_benchmark "$OCR_ROW$CHAT_ROW") || status=1
  [[ "$out" == *'Benchmark target: org/Chat (spark-vllm-chat, port 8000)'* ]] || status=1
  out=$(ocr_benchmark "$OCR_ROW") && status=1
  [[ "$out" == *'No running Spark vLLM models found'* ]] || status=1
  for ref in ocr spark-vllm-ocr PaddlePaddle/PaddleOCR-VL-1.8; do
    out=$(ocr_benchmark "$OCR_ROW$CHAT_ROW" "$ref") && status=1
    [[ "$out" == *"'${ref}' is an OCR model"* ]] || status=1
  done
  unset -f ocr_benchmark
  [[ "$status" == 0 ]] || printf '%s\n' "$out" >&2
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_systemone_bundle_validates_api_and_runtime() {
  local tmp out status=0
  tmp=$(mktemp -d); make_prepared_bundle "$tmp/bundle"
  jq 'del(.model_source,.initializer,.defaults.draft_model,.defaults.speculative_tokens) |
    .defaults.vllm_args=["vllm","serve","Org/Prepared","--revision","abcdef1"] |
    .api={type:"systemone"} | .runtime.command=["python3","/serve.py"]' \
    "$tmp/bundle/bundle.json" > "$tmp/new.json"
  mv "$tmp/new.json" "$tmp/bundle/bundle.json"
  HOME="$tmp/home" "$SPARK" bundle validate "$tmp/bundle" >/dev/null 2>&1 || status=1
  jq 'del(.runtime.command)' "$tmp/bundle/bundle.json" > "$tmp/new.json"
  mv "$tmp/new.json" "$tmp/bundle/bundle.json"
  out=$(HOME="$tmp/home" "$SPARK" bundle validate "$tmp/bundle" 2>&1) && status=1
  [[ "$out" == *'Invalid bundle runtime'* ]] || status=1
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_systemone_alias_capture_replays_custom_runtime() {
  local tmp fake_bin inspect definition out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"; make_prepared_bundle "$tmp/bundle"
  jq 'del(.model_source,.initializer) | .api={type:"systemone"} | .runtime.command=["python3","/serve.py"]' \
    "$tmp/bundle/bundle.json" > "$tmp/new.json"
  mv "$tmp/new.json" "$tmp/bundle/bundle.json"
  make_model "$tmp/home" Org/Prepared "$KV_CONFIG" abcdef1
  HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle import "$tmp/bundle" >/dev/null 2>&1
  inspect='[{"State":{"Running":true},"Path":"python3","Config":{"Entrypoint":["python3"],
    "Cmd":["/serve.py","Org/Prepared","--revision","abcdef1","--gpu-memory-utilization","0.1","--max-model-len","2048","--max-num-seqs","1","--port","8007","--enforce-eager"],
    "Labels":{"spark.api":"systemone","spark.model":"Org/Prepared","spark.bundle.name":"prepared-test"}}}]'
  definition=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_CONTAINER_INSPECT_JSON="$inspect" \
    bash -c 'source "$1"; alias_capture_definition decision Org/Prepared' _ "$SPARK") || status=1
  jq -e '.kind=="bundle" and .bundle=="prepared-test"' <<<"$definition" >/dev/null || status=1
  jq -n --argjson d "$definition" '{decision:$d}' > "$tmp/home/.config/spark/aliases.json"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    "$SPARK" run decision --dry-run 2>&1) || status=1
  [[ "$out" == *'--entrypoint python3'* && "$out" == *'/serve.py Org/Prepared'* &&
    "$out" == *'spark.api=systemone'* && "$out" == *'--port 8007'* ]] || status=1
  [[ "$status" == 0 ]] || printf '%s\n%s\n' "$definition" "$out" >&2
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_bundle_revision_hash_tracks_permissions() {
  local tmp before executable directory
  tmp=$(mktemp -d); mkdir "$tmp/recipe"
  printf '#!/bin/sh\nexit 0\n' > "$tmp/recipe/setup.sh"
  chmod 755 "$tmp/recipe"; chmod 644 "$tmp/recipe/setup.sh"
  before=$(bash -c 'source "$1"; bundle_content_hash "$2"' _ "$SPARK" "$tmp/recipe")
  chmod 755 "$tmp/recipe/setup.sh"
  executable=$(bash -c 'source "$1"; bundle_content_hash "$2"' _ "$SPARK" "$tmp/recipe")
  chmod 700 "$tmp/recipe"
  directory=$(bash -c 'source "$1"; bundle_content_hash "$2"' _ "$SPARK" "$tmp/recipe")
  rm -rf "$tmp"
  [[ "$before" != "$executable" && "$executable" != "$directory" ]]
}

test_bundle_archive_preserves_metadata() {
  local tmp output status=0
  tmp=$(mktemp -d); mkdir -p "$tmp/recipe/bin"
  printf '#!/bin/sh\nexit 0\n' > "$tmp/recipe/bin/setup.sh"
  printf '{}\n' > "$tmp/recipe/settings.json"
  ln -s settings.json "$tmp/recipe/settings-link"
  chmod 755 "$tmp/recipe" "$tmp/recipe/bin" "$tmp/recipe/bin/setup.sh"
  chmod 644 "$tmp/recipe/settings.json"
  output=$(HOME="$tmp/home" bash -c '
    source "$1"
    umask 077
    hash=$(bundle_content_hash "$2")
    bundle_archive_revision metadata-test "$2" "$hash"
    dest="$BUNDLES_DIR/revisions/metadata-test/$hash"
    [[ "$hash" == "$(bundle_content_hash "$dest")" ]] || exit 1
    [[ -z "$(find "$dest" -type f ! -perm -004 -print)" ]] || exit 1
    [[ -z "$(find "$dest" -type d ! -perm -001 -print)" ]] || exit 1
    [[ "$(readlink "$dest/settings-link")" == "settings.json" ]] || exit 1
    printf "preserved\n"
  ' _ "$SPARK" "$tmp/recipe" 2>&1) || status=$?
  rm -rf "$tmp"
  [[ "$status" == "0" && "$output" == "preserved" ]]
}

test_bundle_pin_reuses_image_without_build() {
  local tmp fake_bin output status=0 pin runs
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  make_prepared_bundle "$tmp/bundle"
  jq 'del(.model_source,.initializer)' "$tmp/bundle/bundle.json" > "$tmp/new.json"
  mv "$tmp/new.json" "$tmp/bundle/bundle.json"
  make_model "$tmp/home" Org/Prepared "$KV_CONFIG" abcdef1
  HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle import "$tmp/bundle" >/dev/null 2>&1
  pin="sha256:$(printf '%064d' 1)"
  mkdir -p "$tmp/home/.config/spark"
  jq -n --arg pin "$pin" '{frozen:{kind:"bundle",backend:"vllm",bundle:"prepared-test",
    model:"Org/Prepared",image_id:$pin,options:{},run_args:[]}}' > "$tmp/home/.config/spark/aliases.json"
  output=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_BUILD_EXIT=99 FAKE_DOCKER_BUILD_FILE="$tmp/build.log" \
    FAKE_DOCKER_ARGS_FILE="$tmp/run.log" "$SPARK" run frozen --no-wait </dev/null 2>&1) || status=$?
  runs=$(cat "$tmp/run.log" 2>/dev/null || true)
  local built=0; [[ ! -s "$tmp/build.log" ]] || built=1
  rm -rf "$tmp"
  [[ "$status" == "0" && "$built" == "0" && "$runs" == *"$pin"* \
    && "$output" == *"Reusing pinned bundle image"* ]]
}

test_bundle_v2_accepts_integrated_and_no_speculation() {
  local tmp fake_bin out status=0 ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_prepared_bundle "$tmp/bundle"
  HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle validate "$tmp/bundle" >/dev/null 2>&1 || ok=1
  jq 'del(.defaults.speculative_tokens) | .defaults.vllm_args = .defaults.vllm_args[0:-2]' "$tmp/bundle/bundle.json" > "$tmp/new.json"
  mv "$tmp/new.json" "$tmp/bundle/bundle.json"
  HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle validate "$tmp/bundle" >/dev/null 2>&1 || ok=1
  jq '.model_source.path="../outside"' "$tmp/bundle/bundle.json" > "$tmp/new.json"
  mv "$tmp/new.json" "$tmp/bundle/bundle.json"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle validate "$tmp/bundle" 2>&1) || status=$?
  [[ "$status" != "0" && "$out" == *"Invalid bundle runtime"* ]] || ok=1
  rm -rf "$tmp"; [[ "$ok" == "0" ]]
}

test_bundle_startup_retries_use_effective_arguments() {
  local mode tmp fake_bin out last first ok=0
  for mode in mamba oom; do
    tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
    make_prepared_bundle "$tmp/bundle"
    jq 'del(.model_source,.initializer) | .defaults.vllm_args +=
      ["--max-num-seqs=8","-cc.cudagraph_mode=PIECEWISE","--disable-log-stats"]' \
      "$tmp/bundle/bundle.json" > "$tmp/new.json"
    mv "$tmp/new.json" "$tmp/bundle/bundle.json"
    make_model "$tmp/home" Org/Prepared "$KV_CONFIG" abcdef1
    HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle import "$tmp/bundle" >/dev/null 2>&1
    out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
      FAKE_RETRY="$mode" FAKE_MAMBA_N=2 FAKE_DOCKER_ARGS_FILE="$tmp/run.log" \
      "$SPARK" run prepared-test </dev/null 2>&1) || ok=1
    first=$(grep '^run .*--label spark.managed=1' "$tmp/run.log" | head -1)
    last=$(grep '^run .*--label spark.managed=1' "$tmp/run.log" | tail -1)
    [[ "$(grep -c '^run .*--label spark.managed=1' "$tmp/run.log")" == "2" && "$out" == *"backend ready"* ]] || ok=1
    [[ "$first" != *"--enforce-eager"* ]] || ok=1
    [[ "$last" == *"-cc.cudagraph_mode=PIECEWISE"* && "$last" == *"--disable-log-stats"* ]] || ok=1
    if [[ "$mode" == "mamba" ]]; then
      [[ "$last" == *"--max-num-seqs 2"* && "$last" != *"--max-num-seqs=8"* && "$last" != *"--max-num-seqs 1"* ]] || ok=1
    else
      [[ "$last" == *"--enforce-eager"* ]] || ok=1
    fi
    [[ "$ok" == "0" ]] || printf '%s\n%s\n' "$out" "$last" >&2
    rm -rf "$tmp"
  done
  [[ "$ok" == "0" ]]
}

test_bundle_capture_uses_live_arguments_after_adjustment() {
  local tmp fake_bin inspect definition replay ok=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  make_prepared_bundle "$tmp/bundle"
  jq 'del(.model_source,.initializer)' "$tmp/bundle/bundle.json" > "$tmp/new.json"
  mv "$tmp/new.json" "$tmp/bundle/bundle.json"
  make_model "$tmp/home" Org/Prepared "$KV_CONFIG" abcdef1
  HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle import "$tmp/bundle" >/dev/null 2>&1
  inspect='[{"State":{"Running":true},"Path":"vllm",
    "Args":["serve","Org/Prepared","--gpu-memory-utilization=0.2","--max-model-len","2048",
      "--max-num-seqs=2","--port","8007","--enforce-eager"],
    "Config":{"Labels":{"spark.model":"Org/Prepared","spark.bundle.name":"prepared-test",
      "spark.bundle.run_args":"[\"--max-num-seqs\",\"8\",\"--max-num-seqs=9\",\"--no-enforce-eager\",\"--disable-log-stats\"]"}}}]'
  definition=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_CONTAINER_INSPECT_JSON="$inspect" \
    bash -c 'source "$1"; alias_capture_definition spark-vllm-prepared Org/Prepared' _ "$SPARK") || ok=1
  jq -e '
    .kind == "bundle" and .model == "Org/Prepared"
    and (.run_args | index("--disable-log-stats") != null)
    and (.run_args | index("--max-num-seqs=9") == null and index("--no-enforce-eager") == null)
    and (.run_args as $a | ($a | index("--max-num-seqs")) as $i | $a[$i+1] == "2")
    and (.run_args as $a | ($a | index("--mem")) as $i | $a[$i+1] == "0.2")
    and (.run_args | index("--enforce-eager") != null)
  ' <<<"$definition" >/dev/null || ok=1
  mkdir -p "$tmp/home/.config/spark"
  jq -n --argjson d "$definition" '{retry:$d}' > "$tmp/home/.config/spark/aliases.json"
  replay=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    "$SPARK" run retry --dry-run 2>&1) || ok=1
  [[ "$replay" == *"--max-num-seqs 2"* && "$replay" == *"--gpu-memory-utilization 0.2"* &&
    "$replay" == *"--max-model-len 2048"* && "$replay" == *"--port 8007"* && "$replay" == *"--enforce-eager"* ]] || ok=1
  [[ "$ok" == "0" ]] || printf '%s\n%s\n' "$definition" "$replay" >&2
  rm -rf "$tmp"; [[ "$ok" == "0" ]]
}

test_bundle_initializer_reuses_artifact_and_dry_run_is_read_only() {
  local tmp fake_bin dry out one two ready ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_prepared_bundle "$tmp/bundle"
  HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle import "$tmp/bundle" >/dev/null 2>&1
  dry=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_INITIALIZER_FILE="$tmp/init.log" \
    "$SPARK" run prepared-test --dry-run 2>&1) || ok=1
  [[ "$dry" == *"Initialization required"* && ! -s "$tmp/init.log" && ! -d "$tmp/home/.cache/huggingface/bundles" ]] || ok=1
  one=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_INITIALIZER_CONFIG="$KV_CONFIG" FAKE_INITIALIZER_FILE="$tmp/init.log" FAKE_DOCKER_ARGS_FILE="$tmp/serve.log" \
    "$SPARK" run prepared-test --no-wait 2>&1) || ok=1
  two=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_INITIALIZER_CONFIG="$KV_CONFIG" FAKE_INITIALIZER_FILE="$tmp/init.log" FAKE_DOCKER_ARGS_FILE="$tmp/serve.log" \
    "$SPARK" run prepared-test --force --no-wait --max-len 2048 2>&1) || ok=1
  [[ "$(wc -l < "$tmp/init.log" | tr -d ' ')" == "1" && "$two" == *"Reusing prepared model"* ]] || ok=1
  [[ "$(cat "$tmp/init.log")" != *"--gpus"* ]] || ok=1
  [[ "$(cat "$tmp/serve.log")" == *"/model"* && "$(cat "$tmp/serve.log")" != *"--revision"* ]] || ok=1
  [[ "$(cat "$tmp/serve.log")" == *"spark.model=Org/Prepared"* ]] || ok=1
  [[ "$(cat "$tmp/serve.log")" == *"VLLM_EXTRA_DIR=/tmp/huggingface/bundles/"* ]] || ok=1
  ready=$(find "$tmp/home/.cache/huggingface/bundles" -name .spark-ready.json)
  [[ -n "$ready" ]] || ok=1
  if [[ "$ok" != "0" ]]; then printf '%s\n%s\n%s\n' "$dry" "$one" "$two" >&2; fi
  rm -rf "$tmp"; [[ "$ok" == "0" ]]
}

test_bundle_initializer_failure_preserves_running_service_and_can_retry() {
  local tmp fake_bin out status=0 ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_prepared_bundle "$tmp/bundle"
  HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle import "$tmp/bundle" >/dev/null 2>&1
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_MANAGED=$'spark-vllm-Org--Prepared\tOrg/Prepared\t8000\t12\t1\t1\n' \
    FAKE_INITIALIZER_CONFIG="$KV_CONFIG" FAKE_INITIALIZER_EXIT=42 FAKE_DOCKER_STOP_FILE="$tmp/stop.log" \
    "$SPARK" run prepared-test --force --no-wait 2>&1) || status=$?
  [[ "$status" != "0" && "$out" == *"initialization failed"* && ! -s "$tmp/stop.log" ]] || ok=1
  [[ -z "$(find "$tmp/home/.cache/huggingface/bundles" -name .spark-ready.json -o -name .spark-init.lock)" ]] || ok=1
  HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_INITIALIZER_CONFIG="$KV_CONFIG" "$SPARK" run prepared-test --no-wait >/dev/null 2>&1 || ok=1
  rm -rf "$tmp"; [[ "$ok" == "0" ]]
}

test_model_resolution_honors_requested_revision() {
  local tmp out ok=0
  tmp=$(mktemp -d)
  make_model "$tmp/home" Org/Revision "$KV_CONFIG" abc1234
  make_model "$tmp/home" Org/Revision "$KV_CONFIG" def5678
  out=$(HOME="$tmp/home" bash -c 'source "$1"; resolve_model_path Org/Revision abc1234; ! resolve_model_path Org/Revision deadbeef' _ "$SPARK") || ok=1
  [[ "$out" == *"/snapshots/abc1234"* && "$out" != *"def5678"* ]] || ok=1
  rm -rf "$tmp"; [[ "$ok" == "0" ]]
}


test_prepared_bundle_alias_replays_pinned_revision_and_local_path() {
  local tmp fake_bin ready artifact load_path hash inspect out replay ok=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  make_prepared_bundle "$tmp/bundle"
  HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle import "$tmp/bundle" >/dev/null 2>&1
  HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_INITIALIZER_CONFIG="$KV_CONFIG" \
    "$SPARK" run prepared-test --no-wait >/dev/null 2>&1 || ok=1
  ready=$(find "$tmp/home/.cache/huggingface/bundles" -name .spark-ready.json)
  artifact=$(basename "$(dirname "$ready")")
  hash=$(find "$tmp/home/.local/share/spark/bundles/revisions/prepared-test" -mindepth 1 -maxdepth 1 -type d | head -1)
  hash=$(basename "$hash")
  load_path="/tmp/huggingface/bundles/prepared-test/$artifact/model"
  inspect=$(jq -nc --arg path "$load_path" --arg hash "$hash" '[{
    State:{Running:true},Path:"vllm",Args:["serve",$path],
    Config:{Entrypoint:["vllm","serve"],Cmd:[$path],Image:"spark/bundle-prepared-test:latest",Env:[],
      Labels:{"spark.model":"Org/Prepared","spark.model.load_path":$path,"spark.bundle.name":"prepared-test","spark.bundle.hash":$hash}},
    Image:("sha256:"+("a"*64))}]')
  out=$(printf '1\n' | HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_ASSUME_INTERACTIVE=1 \
    FAKE_MANAGED=$'spark-vllm-prepared\tOrg/Prepared\t8000\t12\t1\t0\n' FAKE_CONTAINER_INSPECT_JSON="$inspect" \
    "$SPARK" alias capture prepared-replay 2>&1) || ok=1
  jq -e --arg hash "$hash" '."prepared-replay".bundle_hash == $hash and ."prepared-replay".model == "Org/Prepared" and ."prepared-replay".image_id == ("sha256:"+("a"*64))' \
    "$tmp/home/.config/spark/aliases.json" >/dev/null || ok=1
  jq '.initializer.version="two" | .runtime.env.VLLM_EXTRA_DIR="changed"' "$tmp/bundle/bundle.json" > "$tmp/new.json"
  mv "$tmp/new.json" "$tmp/bundle/bundle.json"
  HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle import "$tmp/bundle" --force >/dev/null 2>&1
  replay=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    "$SPARK" run prepared-replay --dry-run --gpu-memory-utilization=0.2 --max-model-len 2048 2>&1) || ok=1
  [[ "$replay" == *"Reusing prepared model"* && "$replay" == *"$load_path"* && "$replay" == *"--gpu-memory-utilization 0.2"* && "$replay" == *"--max-model-len 2048"* ]] || ok=1
  [[ "$replay" != *"VLLM_EXTRA_DIR=changed"* ]] || ok=1
  if [[ "$ok" != "0" ]]; then printf '%s\n%s\n' "$out" "$replay" >&2; fi
  rm -rf "$tmp"; [[ "$ok" == "0" ]]
}

test_engine_memory_observations_expire_after_restart() {
  local tmp fake_bin out old ok=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_STARTED_AT=first \
    FAKE_DOCKER_LOGS=$'INFO Available KV cache memory: 14.90 GiB\nINFO GPU KV cache size: 131,072 tokens' \
    bash -c 'source "$1"; engine_memory_json spark-vllm-test' _ "$SPARK") || ok=1
  jq -e '.kv_gib == 14.9 and .kv_tokens == 131072 and .source == "vllm-startup-log"' <<<"$out" >/dev/null || ok=1
  old=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_STARTED_AT=second \
    bash -c 'source "$1"; engine_memory_json spark-vllm-test' _ "$SPARK") || ok=1
  [[ "$old" == "null" ]] || ok=1
  rm -rf "$tmp"; [[ "$ok" == "0" ]]
}

test_bundle_catalog_embeds_and_validates_builtin() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin list show gemma_show assets
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  list=$(umask 077; HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" bundle list --json 2>&1)
  show=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" bundle show qwen38-dflash2-lookup 2>&1)
  gemma_show=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" bundle show gemma4-dspark6-lookup 2>&1)
  local ok=0
  jq -e '.[] | select(.name == "qwen38-dflash2-lookup" and .source == "built-in")' <<<"$list" >/dev/null || ok=1
  jq -e '.[] | select(.name == "gemma4-dspark6-lookup" and .source == "built-in")' <<<"$list" >/dev/null || ok=1
  [[ "$show" == *"DFlash2 W4A16"* && "$show" == *"--lookup"* ]] || ok=1
  [[ "$gemma_show" == *"DSpark k6"* && "$gemma_show" == *"--lookup"* ]] || ok=1
  assets="${tmp}/home/.local/share/spark/bundles/builtin"
  # Docker COPY retains source modes: all public assets must be readable and
  # directories traversable by the image's non-root runtime, even under 077.
  [[ -z "$(find "$assets" -type f ! -perm -004 -print)" ]] || ok=1
  [[ -z "$(find "$assets" -type d ! -perm -005 -print)" ]] || ok=1
  [[ -x "${assets}/vllm/qwen38-flash-ultrafast/model-build/build.sh" ]] || ok=1
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" bundle validate \
    "${ROOT_DIR}/bundles/vllm/qwen38-dflash2-lookup" >/dev/null 2>&1 || ok=1
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" bundle validate \
    "${ROOT_DIR}/bundles/vllm/gemma4-dspark6-lookup" >/dev/null 2>&1 || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_bundle_remove_accepts_multiple_names() {
  local tmp imported out blocked_out duplicate_out status=0 ok=0
  tmp=$(mktemp -d)
  imported="${tmp}/home/.local/share/spark/bundles/imported"
  mkdir -p "${imported}/alpha" "${imported}/beta" "${imported}/keep"
  printf 'alpha\n' > "${imported}/alpha/marker"
  printf 'beta\n' > "${imported}/beta/marker"

  out=$(printf 'y\n' | HOME="${tmp}/home" "$SPARK" bundle remove alpha beta)
  [[ "$out" == *"Remove 2 imported bundles (alpha, beta)?"* ]] || ok=1
  [[ "$out" == *"Removed 2 bundles: alpha, beta"* ]] || ok=1
  [[ ! -e "${imported}/alpha" && ! -e "${imported}/beta" && -d "${imported}/keep" ]] || ok=1

  set +e
  blocked_out=$(printf 'y\n' | HOME="${tmp}/home" "$SPARK" bundle remove keep qwen38-dflash2-lookup 2>&1)
  status=$?
  set -e
  [[ "$status" -ne 0 && "$blocked_out" == *"Built-in bundles cannot be removed."* ]] || ok=1
  [[ -d "${imported}/keep" ]] || ok=1

  duplicate_out=$(printf 'y\n' | HOME="${tmp}/home" "$SPARK" bundle remove keep keep)
  [[ "$duplicate_out" == *"Remove imported bundle 'keep'?"* ]] || ok=1
  [[ "$duplicate_out" == *"Removed bundle 'keep'"* && ! -e "${imported}/keep" ]] || ok=1

  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_bundle_validation_requires_declared_applied_patches() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin undeclared unapplied docker_tmp out status=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  undeclared="${tmp}/undeclared"
  unapplied="${tmp}/unapplied"
  cp -R "${ROOT_DIR}/bundles/vllm/qwen38-dflash2-lookup" "$undeclared"
  cp -R "${ROOT_DIR}/bundles/vllm/qwen38-dflash2-lookup" "$unapplied"

  printf '%s\n' 'unused' > "${undeclared}/patches/unused.patch"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" bundle validate "$undeclared" 2>&1) \
    && status=0 || status=$?
  local ok=0
  [[ "$status" -ne 0 && "$out" == *"Patch file is not declared in bundle.json: patches/unused.patch"* ]] || ok=1

  docker_tmp="${tmp}/Dockerfile"
  sed '/^[[:space:]]*< \/tmp\/qwen38-patches\/qwen3-dflash-w4a16.patch;/d' \
    "${unapplied}/Dockerfile" > "$docker_tmp"
  mv "$docker_tmp" "${unapplied}/Dockerfile"
  status=0
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" bundle validate "$unapplied" 2>&1) \
    && status=0 || status=$?
  [[ "$status" -ne 0 && "$out" == *"Declared patch is not applied by Dockerfile: patches/qwen3-dflash-w4a16.patch"* ]] || ok=1

  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_bundle_sync_checks_git_catalog() {
  local tmp fake_bin output check_output standalone outside status=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  output=$(cd "$ROOT_DIR" && HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    "$SPARK" bundle sync 2>&1)
  check_output=$(cd "$ROOT_DIR" && HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    "$SPARK" bundle sync --check 2>&1)
  local ok=0
  [[ "$output" == *"Synchronized 7 built-in bundle(s) into spark"* ]] || ok=1
  [[ "$check_output" == *"Built-in bundles are synchronized (7)"* ]] || ok=1

  standalone="${tmp}/standalone-spark"
  outside="${tmp}/outside"
  cp "$SPARK" "$standalone"
  chmod +x "$standalone"
  mkdir -p "$outside"
  output=$(cd "$outside" && HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    "$standalone" bundle sync --check 2>&1) && status=0 || status=$?
  [[ "$status" -ne 0 && "$output" == *"Cannot find the Spark source repository"* ]] || ok=1

  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

make_bundle_submit_origin() {
  local origin="$1" head
  head=$(git -C "$ROOT_DIR" rev-parse HEAD)
  git clone --quiet --bare "$ROOT_DIR" "$origin"
  git --git-dir="$origin" branch -f main "$head"
  git --git-dir="$origin" symbolic-ref HEAD refs/heads/main
}

test_bundle_submit_dry_run_prepares_new_and_updated_changes() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin origin new_source update_source manifest_tmp new_out update_out status=0 no_change_out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  origin="${tmp}/origin.git"
  make_bundle_submit_origin "$origin"

  new_source="${tmp}/new-bundle"
  cp -R "${ROOT_DIR}/bundles/vllm/qwen38-dflash2-lookup" "$new_source"
  manifest_tmp="${tmp}/bundle.json"
  jq '.name="submit-new-bundle"' "${new_source}/bundle.json" > "$manifest_tmp"
  mv "$manifest_tmp" "${new_source}/bundle.json"
  new_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_BUNDLE_SUBMIT_REPO_URL="$origin" SPARK_BUNDLE_SUBMIT_TMP_ROOT="$tmp" \
    "$SPARK" bundle submit "$new_source" --dry-run 2>&1)

  update_source="${tmp}/update-bundle"
  cp -R "${ROOT_DIR}/bundles/vllm/qwen38-dflash2-lookup" "$update_source"
  printf '\nSubmission update test.\n' >> "${update_source}/README.md"
  update_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_BUNDLE_SUBMIT_REPO_URL="$origin" SPARK_BUNDLE_SUBMIT_TMP_ROOT="$tmp" \
    "$SPARK" bundle submit "$update_source" --draft --dry-run 2>&1)

  no_change_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_BUNDLE_SUBMIT_REPO_URL="$origin" SPARK_BUNDLE_SUBMIT_TMP_ROOT="$tmp" \
    "$SPARK" bundle submit qwen38-dflash2-lookup --dry-run 2>&1) && status=0 || status=$?
  local ok=0
  [[ "$new_out" == *"Change:   new"* && "$new_out" == *"Dry run complete"* ]] || ok=1
  [[ "$update_out" == *"Change:   update"* && "$update_out" == *"Dry run complete"* ]] || ok=1
  [[ "$status" -ne 0 && "$no_change_out" == *"There is nothing to submit"* ]] || ok=1
  git --git-dir="$origin" for-each-ref --format='%(refname)' refs/heads/spark-bundle/ | grep -q . && ok=1
  find "$tmp" -maxdepth 1 -type d -name 'spark-bundle-submit.*' | grep -q . && ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_bundle_submit_opens_confirmed_draft_pr() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin origin source manifest_tmp gh_log out refs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  origin="${tmp}/origin.git"
  make_bundle_submit_origin "$origin"
  source="${tmp}/published-bundle"
  cp -R "${ROOT_DIR}/bundles/vllm/qwen38-dflash2-lookup" "$source"
  manifest_tmp="${tmp}/bundle.json"
  jq '.name="submit-published-bundle"' "${source}/bundle.json" > "$manifest_tmp"
  mv "$manifest_tmp" "${source}/bundle.json"
  gh_log="${tmp}/gh.log"
  cat > "${fake_bin}/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${FAKE_GH_LOG}"
case "$*" in
  "auth status --hostname github.com") exit 0 ;;
  "api user --jq .login") printf 'spark-tester\n' ;;
  *"--json viewerPermission --jq .viewerPermission") printf 'WRITE\n' ;;
  pr\ create\ *) printf 'https://github.com/massimo92/spark/pull/123\n' ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "${fake_bin}/gh"
  out=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 \
    FAKE_GH_LOG="$gh_log" SPARK_BUNDLE_SUBMIT_REPO_URL="$origin" \
    SPARK_BUNDLE_SUBMIT_TMP_ROOT="$tmp" \
    "$SPARK" bundle submit "$source" --draft 2>&1)
  refs=$(git --git-dir="$origin" for-each-ref --format='%(refname)' \
    'refs/heads/spark-bundle/submit-published-bundle-*')
  local ok=0
  [[ "$out" == *"Pull request opened: https://github.com/massimo92/spark/pull/123"* ]] || ok=1
  [[ -n "$refs" ]] || ok=1
  grep -q -- '--draft' "$gh_log" || ok=1
  find "$tmp" -maxdepth 1 -type d -name 'spark-bundle-submit.*' | grep -q . && ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_bundle_submit_uses_fork_without_write_permission() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin origin fork source manifest_tmp gh_log out fork_refs origin_refs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  origin="${tmp}/origin.git"; fork="${tmp}/fork.git"
  make_bundle_submit_origin "$origin"
  git clone --quiet --bare "$origin" "$fork"
  source="${tmp}/fork-bundle"
  cp -R "${ROOT_DIR}/bundles/vllm/qwen38-dflash2-lookup" "$source"
  manifest_tmp="${tmp}/bundle.json"
  jq '.name="submit-fork-bundle"' "${source}/bundle.json" > "$manifest_tmp"
  mv "$manifest_tmp" "${source}/bundle.json"
  gh_log="${tmp}/gh.log"
  cat > "${fake_bin}/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${FAKE_GH_LOG}"
case "$*" in
  "auth status --hostname github.com") exit 0 ;;
  "api user --jq .login") printf 'spark-tester\n' ;;
  *"--json viewerPermission --jq .viewerPermission") printf 'READ\n' ;;
  "repo view spark-tester/spark --json parent --jq "*) printf 'massimo92/spark\n' ;;
  pr\ create\ *) printf 'https://github.com/massimo92/spark/pull/124\n' ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "${fake_bin}/gh"
  out=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 \
    FAKE_GH_LOG="$gh_log" SPARK_BUNDLE_SUBMIT_REPO_URL="$origin" \
    SPARK_BUNDLE_SUBMIT_FORK_URL="$fork" SPARK_BUNDLE_SUBMIT_TMP_ROOT="$tmp" \
    "$SPARK" bundle submit "$source" 2>&1)
  fork_refs=$(git --git-dir="$fork" for-each-ref --format='%(refname)' \
    'refs/heads/spark-bundle/submit-fork-bundle-*')
  origin_refs=$(git --git-dir="$origin" for-each-ref --format='%(refname)' \
    'refs/heads/spark-bundle/submit-fork-bundle-*')
  local ok=0
  [[ "$out" == *"Pull request opened: https://github.com/massimo92/spark/pull/124"* ]] || ok=1
  [[ -n "$fork_refs" && -z "$origin_refs" ]] || ok=1
  grep -q -- '--head spark-tester:spark-bundle/submit-fork-bundle-' "$gh_log" || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_bundle_imports_external_folder_and_run_builds_with_docker_cache() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin source manifest_tmp build_file list
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  source="${tmp}/external-bundle"
  cp -R "${ROOT_DIR}/bundles/vllm/qwen38-dflash2-lookup" "$source"
  manifest_tmp="${tmp}/bundle.json"
  jq '.name="external-bundle"' "${source}/bundle.json" > "$manifest_tmp"
  mv "$manifest_tmp" "${source}/bundle.json"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" bundle import "$source" >/dev/null 2>&1
  list=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" bundle list --json 2>&1)
  build_file="${tmp}/docker-build"
  make_model "${tmp}/home" "sakamakismile/Qwen3.8-27B-MTP-NVFP4" "$KV_CONFIG"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_BUILD_FILE="$build_file" "$SPARK" run external-bundle --no-wait >/dev/null 2>&1
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_BUILD_FILE="$build_file" "$SPARK" run external-bundle --no-wait >/dev/null 2>&1
  local ok=0
  jq -e '.[] | select(.name == "external-bundle" and .source == "imported")' <<<"$list" >/dev/null || ok=1
  [[ "$(grep -c '^build ' "$build_file")" -eq 2 ]] || ok=1
  [[ "$(cat "$build_file")" == *"-t spark/bundle-external-bundle:latest"* ]] || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_bundle_run_resolves_defaults_and_dynamic_options() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output unbuilt_output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "sakamakismile/Qwen3.8-27B-MTP-NVFP4" "$KV_CONFIG"
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    "$SPARK" run qwen38-dflash2-lookup --dry-run --max-len 32768 --lookup false \
      --disable-log-stats 2>&1)
  local ok=0
  [[ "$output" == *"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"* ]] || ok=1
  [[ "$output" == *"--max-model-len 32768"* ]] || ok=1
  [[ "$output" == *"--speculative-config"* && "$output" == *"num_speculative_tokens"* ]] || ok=1
  [[ "$output" == *"VLLM_DFLASH2_LOOKUP=0"* ]] || ok=1
  [[ "$output" == *"--disable-log-stats"* ]] || ok=1
  [[ "$output" == *"spark.bundle.name=qwen38-dflash2-lookup"* ]] || ok=1
  [[ "$output" == *"--restart unless-stopped"* ]] || ok=1
  [[ "$output" != *"VLLM_SPEC_DECODE_ATTN"* ]] || ok=1
  unbuilt_output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE_EXISTS=0 "$SPARK" run qwen38-dflash2-lookup --dry-run 2>&1) || ok=1
  [[ "$unbuilt_output" == *"spark/bundle-qwen38-dflash2-lookup:latest"* ]] || ok=1
  [[ "$unbuilt_output" == *"Docker command that would be executed"* ]] || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_alias_create_from_bundle_stores_bundle_and_adjustments() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin aliases output create_output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "sakamakismile/Qwen3.8-27B-MTP-NVFP4" "$KV_CONFIG"
  if ! create_output=$(printf 'b6\n\nn\n\n\n\n\n\nn\nfalse\n\n\n\n' | \
    HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 \
    "$SPARK" alias create qwen-bundle-alias 2>&1); then
    printf '%s\n' "$create_output" >&2
    rm -rf "$tmp"
    return 1
  fi
  aliases="${tmp}/home/.config/spark/aliases.json"
  local ok=0
  jq -e '
    .["qwen-bundle-alias"].kind == "bundle"
    and .["qwen-bundle-alias"].bundle == "qwen38-dflash2-lookup"
    and (.["qwen-bundle-alias"] | has("bundle_hash") | not)
    and .["qwen-bundle-alias"].run_args == []
    and .["qwen-bundle-alias"].options.lookup == false
  ' "$aliases" >/dev/null || ok=1
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    "$SPARK" run qwen-bundle-alias --dry-run 2>&1) || ok=1
  [[ "$output" == *"VLLM_DFLASH2_LOOKUP=0"* ]] || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_total_mem_detection_positive() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output mem
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  # Bare config → need ~0, so it fits as long as detection yields a positive total.
  make_model "${tmp}/home" "Org/Bare" '{ "model_type":"qwen3", "max_position_embeddings":4096 }'

  # Do NOT pin SPARK_TOTAL_MEM_GB — this exercises real detection (/proc or sysctl).
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_OS_RESERVE_GB=0 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Bare --dry-run 2>&1)
  mem=$(printf '%s\n' "$output" | sed -n 's/.*Machine:[[:space:]]*\([0-9][0-9]*\) GB total.*/\1/p')
  rm -rf "$tmp"

  [[ "$mem" =~ ^[0-9]+$ ]] && [[ "$mem" -gt 0 ]]
}

test_need_based_fraction() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Qwen/Qwen3-30B --dry-run 2>&1)
  rm -rf "$tmp"

  [[ "$output" == *"KV cache:  24.0 GB"* ]] &&
    [[ "$output" == *"Weights:   14.0 GB"* ]] &&
    [[ "$output" == *"--gpu-memory-utilization 0.34"* ]] &&
    [[ "$output" == *"--max-model-len 262144"* ]]
}

test_fp8_halves_kv() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Qwen/Qwen3-30B --dry-run --kv-cache-dtype fp8 2>&1)
  rm -rf "$tmp"

  [[ "$output" == *"KV cache:  12.0 GB"* ]] &&
    [[ "$output" == *"--kv-cache-dtype fp8"* ]]
}

test_text_config_nested() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/MM" '{ "model_type":"llava", "architectures":["LlavaForConditionalGeneration"],
    "vision_config": {"hidden_size": 1024},
    "text_config": { "num_hidden_layers":32, "num_key_value_heads":8, "head_dim":128,
      "num_attention_heads":32, "hidden_size":4096, "max_position_embeddings":131072 } }'

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/MM --dry-run 2>&1)
  rm -rf "$tmp"

  # KV must be computed from text_config, not 0.
  [[ "$output" != *"KV cache:  0 GB"* ]] &&
    [[ "$output" == *"KV cache:"* ]] &&
    [[ "$output" != *"lacks KV cache fields"* ]]
}

test_missing_kv_fields_warns_not_aborts() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Bare" '{ "model_type":"qwen3", "architectures":["Qwen3ForCausalLM"], "max_position_embeddings":4096 }'

  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Bare --dry-run 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [[ "$status" -eq 0 ]] && [[ "$output" == *"lacks KV cache fields"* ]]
}

test_capacity_verification_aborts() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"

  # A live model reserving 100 GB; budget is 121-10=111, so weights (14) alone don't fit
  # in the 11 GB free -> aborts non-interactively (no context helps).
  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    FAKE_MANAGED='spark-vllm-big\torg/big\t8000\t100.0\t80.0\t20.0\n' \
    "$SPARK" run Qwen/Qwen3-30B </dev/null 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [[ "$status" -ne 0 ]] &&
    [[ "$output" == *"Not enough memory"* ]] &&
    [[ "$output" == *"Needs:      41.0 GB"* ]] &&
    [[ "$output" == *"org/big"* ]] &&
    [[ "$output" == *"won't help"* ]]
}

test_port_auto_skips_busy() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    FAKE_MANAGED='spark-vllm-mini\torg/mini\t8000\t5.0\t3.0\t2.0\n' \
    "$SPARK" run Qwen/Qwen3-30B --dry-run 2>&1)
  rm -rf "$tmp"

  [[ "$output" == *"--port 8001"* ]]
}

test_gateway_yaml_per_model() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin yaml main_block
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  cat > "${tmp}/home/.config/spark/gateway.json" <<'EOF'
{ "enabled": true, "port": 4000, "main": {"provider":"vllm","model":"org/B"}, "providers": {
  "vllm": { "enabled": true, "port": 8000 }, "openrouter": { "enabled": false },
  "ollama": { "enabled": false }, "zen": { "enabled": false }, "together": { "enabled": false } } }
EOF

  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_MANAGED='spark-vllm-a\torg/A\t8000\t40.0\t30.0\t10.0\nspark-vllm-b\torg/B\t8001\t60.0\t55.0\t5.0\n' \
    "$SPARK" gateway start >/dev/null 2>&1 || true
  yaml=$(cat "${tmp}/home/.config/spark/litellm_config.yaml" 2>/dev/null || echo "")
  main_block=$(printf '%s\n' "$yaml" | awk '
    /model_name: "main"/ { found=1; next }
    found && /model_name:/ { exit }
    found { print }
  ')
  rm -rf "$tmp"

  [[ "$yaml" == *'model_name: "vllm/org/A"'* ]] &&
    [[ "$yaml" == *'model_name: "vllm/org/B"'* ]] &&
    [[ "$main_block" == *'model: "openai/org/B"'* ]] &&
    [[ "$main_block" == *'api_base: "http://localhost:8001/v1"'* ]] &&
    [[ "$yaml" != *'model_name: "vllm/*"'* ]]
}


# --- Named instances: one model can run as several vLLM instances ---

INSTANCE_MODEL="Qwen/Qwen3.5-9B"

test_instance_names_generated_from_explicit_flags() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out units ok=0 expected
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "$INSTANCE_MODEL" "$KV_CONFIG"
  instance_dry_run() {
    HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
      "$SPARK" run "$INSTANCE_MODEL" --dry-run "$@" </dev/null 2>&1
  }
  out=$(instance_dry_run) || ok=1
  [[ "$out" == *"--name spark-vllm-qwen3.5-9b "* && "$out" == *"spark.instance=qwen3.5-9b "* ]] || ok=1
  out=$(instance_dry_run --max-len 16384) || ok=1
  [[ "$out" == *"--name spark-vllm-qwen3.5-9b-16k "* && "$out" == *"spark.instance=qwen3.5-9b-16k "* ]] || ok=1
  out=$(instance_dry_run --kv-cache-dtype fp8 --max-len 16384 -- \
    --speculative-config '{"method":"mtp","num_speculative_tokens":2}') || ok=1
  [[ "$out" == *"spark.instance=qwen3.5-9b-kv8-16k-mtp2 "* ]] || ok=1
  out=$(instance_dry_run --max-num-seqs 5 --max-len 53248) || ok=1
  [[ "$out" == *"spark.instance=qwen3.5-9b-c5-52k "* ]] || ok=1
  # Non-naming flags (memory, eager) keep the default instance.
  out=$(instance_dry_run --mem 0.3 --enforce-eager) || ok=1
  [[ "$out" == *"spark.instance=qwen3.5-9b "* ]] || ok=1
  out=$(instance_dry_run --max-len 16384 --name chat-fast) || ok=1
  [[ "$out" == *"--name spark-vllm-chat-fast "* && "$out" == *"spark.instance=chat-fast "* ]] || ok=1
  if HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" run "$INSTANCE_MODEL" --name 'bad/name' --dry-run \
      </dev/null >/dev/null 2>&1; then ok=1; fi
  units=$(HOME="${tmp}/home" bash -c '
    source "$1"
    instance_ctx_label 131072; printf " "
    instance_ctx_label 16384; printf " "
    printf "%s " "$(instance_generated_name Org/Model-8B fp8 4 32768 "$(instance_spec_label "{\"method\":\"dflash\",\"num_speculative_tokens\":3}")")"
    instance_config_descriptor "[\"Org/M\",\"--kv-cache-dtype\",\"fp8\",\"--max-model-len\",\"16384\",\"--max-num-seqs\",\"5\",\"--speculative-config\",\"{\\\"method\\\":\\\"mtp\\\",\\\"num_speculative_tokens\\\":2}\"]"
  ' _ "$SPARK") || ok=1
  expected="128k 16k model-8b-kv8-c4-32k-dflash3 kv8 · c5 · 16k · mtp2"
  [[ "$units" == "$expected" ]] || { printf 'units: %s\n' "$units" >&2; ok=1; }
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_alias_launch_uses_alias_instance_name_and_free_port() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out ok=0 managed
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "$INSTANCE_MODEL" "$KV_CONFIG"
  mkdir -p "${tmp}/home/.config/spark"
  jq -n --arg model "$INSTANCE_MODEL" '{
    fast: {kind:"guided", backend:"vllm", model:$model, run_args:["--max-len","16384"]},
    pinned: {kind:"captured-vllm", backend:"vllm", model:$model,
      image:"eugr/spark-vllm:latest", image_id:("sha256:" + ("a" * 64)), vllm_entrypoint:true, env:{},
      vllm_args:["vllm","serve",$model,"--gpu-memory-utilization","0.2","--max-model-len","4096","--port","8000"]}
  }' > "${tmp}/home/.config/spark/aliases.json"
  managed=$'spark-vllm-qwen3.5-9b\tQwen/Qwen3.5-9B\t8000\t10\t5\t5\n'
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run fast --dry-run </dev/null 2>&1) || ok=1
  [[ "$out" == *"--name spark-vllm-fast "* && "$out" == *"spark.instance=fast "* ]] || ok=1
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run fast --name fast-b --dry-run </dev/null 2>&1) || ok=1
  [[ "$out" == *"spark.instance=fast-b "* ]] || ok=1
  # The captured alias's stored port belongs to a running instance: use the next free one.
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_MANAGED="$managed" \
    "$SPARK" run pinned --dry-run </dev/null 2>&1) || ok=1
  [[ "$out" == *"spark.instance=pinned "* && "$out" == *"--port 8001"* && "$out" != *"--port 8000"* ]] || ok=1
  [[ "$out" == *"Port 8000 is used by another instance; using port 8001"* ]] || ok=1
  # An explicit --port for this run still wins.
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_MANAGED="$managed" \
    "$SPARK" run pinned --port 8000 --dry-run </dev/null 2>&1) || ok=1
  [[ "$out" == *"--port 8000"* && "$out" != *"using port 8001"* ]] || ok=1
  [[ "$ok" == "0" ]] || printf '%s\n' "$out" >&2
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_two_instances_of_one_model_coexist_and_force_replaces_one() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status=0 ok=0 tsv stops
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "$INSTANCE_MODEL" "$KV_CONFIG"
  instance_run() {
    HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_STOP_FILE="${tmp}/stops" \
      "$SPARK" run "$INSTANCE_MODEL" "$@" --no-wait </dev/null 2>&1
  }
  out=$(instance_run) || ok=1
  out=$(instance_run --max-len 16384) || ok=1
  tsv="${tmp}/home/.config/spark/test-launched-models.tsv"
  [[ "$(awk -F '\t' '$2 == "Qwen/Qwen3.5-9B"' "$tsv" | wc -l | tr -d ' ')" == "2" ]] || ok=1
  [[ "$(cut -f1 "$tsv" | sort | tr '\n' ' ')" == "spark-vllm-qwen3.5-9b spark-vllm-qwen3.5-9b-16k " ]] || ok=1
  [[ "$(cut -f7 "$tsv" | sort | tr '\n' ' ')" == "qwen3.5-9b qwen3.5-9b-16k " ]] || ok=1
  [[ "$(cut -f3 "$tsv" | sort -u | wc -l | tr -d ' ')" == "2" ]] || ok=1
  # Same instance name collides; the error names the instance and suggests --name.
  out=$(instance_run --max-len 16384) || status=$?
  [[ "$status" != "0" && "$out" == *"Instance 'qwen3.5-9b-16k' is already running"* && "$out" == *"--name"* ]] || ok=1
  # --force replaces only that instance.
  : > "${tmp}/stops"
  out=$(instance_run --max-len 16384 --force) || ok=1
  stops=$(cat "${tmp}/stops")
  [[ "$stops" == *"spark-vllm-qwen3.5-9b-16k"* ]] || ok=1
  ! grep -Eq '(^| )spark-vllm-qwen3.5-9b$' "${tmp}/stops" || ok=1
  [[ "$(wc -l < "$tsv" | tr -d ' ')" == "2" ]] || ok=1
  [[ "$ok" == "0" ]] || { printf '%s\n' "$out" >&2; cat "$tsv" "${tmp}/stops" >&2; }
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

INSTANCES_OF_ALPHA='spark-vllm-alpha\torg/Alpha\t8000\t10\t5\t5\nspark-vllm-alpha-16k\torg/Alpha\t8001\t10\t5\t5\talpha-16k\n'

test_ambiguous_model_ref_lists_instances_and_legacy_resolves() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status=0 ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$INSTANCES_OF_ALPHA" \
    FAKE_DOCKER_STOP_FILE="${tmp}/stops" "$SPARK" stop org/Alpha 2>&1) || status=$?
  [[ "$status" != "0" && "$out" == *"several running instances"* ]] || ok=1
  [[ "$out" == *"alpha (spark-vllm-alpha)"* && "$out" == *"alpha-16k (spark-vllm-alpha-16k)"* ]] || ok=1
  [[ ! -s "${tmp}/stops" ]] || ok=1
  # The unlabeled (legacy) container is the default instance of its model.
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$INSTANCES_OF_ALPHA" \
    FAKE_DOCKER_STOP_FILE="${tmp}/stops" "$SPARK" stop alpha >/dev/null 2>&1 || ok=1
  grep -Eq '(^| )spark-vllm-alpha$' "${tmp}/stops" || ok=1
  ! grep -q 'spark-vllm-alpha-16k' "${tmp}/stops" || ok=1
  : > "${tmp}/stops"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$INSTANCES_OF_ALPHA" \
    FAKE_DOCKER_STOP_FILE="${tmp}/stops" "$SPARK" stop alpha-16k >/dev/null 2>&1 || ok=1
  grep -q 'spark-vllm-alpha-16k' "${tmp}/stops" || ok=1
  # Benchmark accepts an instance name and refuses an ambiguous model id.
  status=0
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$INSTANCES_OF_ALPHA" \
    "$SPARK" benchmark --model org/Alpha --dry-run 2>&1) || status=$?
  [[ "$status" != "0" && "$out" == *"alpha-16k (spark-vllm-alpha-16k)"* ]] || ok=1
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$INSTANCES_OF_ALPHA" \
    "$SPARK" benchmark --instance alpha-16k --dry-run 2>&1) || ok=1
  [[ "$out" == *"Benchmark target: org/Alpha (spark-vllm-alpha-16k, port 8001)"* ]] || ok=1
  [[ "$out" == *"Instance:        alpha-16k"* ]] || ok=1
  [[ "$ok" == "0" ]] || printf '%s\n' "$out" >&2
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

DEMO_INSTANCES='spark-vllm-demo-9b\torg/demo-9b\t8000\t10\t5\t5\tdemo-9b\nspark-vllm-demo-9b-kv8\torg/demo-9b\t8001\t10\t5\t5\tdemo-9b-kv8\n'
DEMO_NAMES='spark-vllm-demo-9b\nspark-vllm-demo-9b-kv8\n'

# Regression: "demo-9b-mtp" slugifies to "demo-9b"; stop/logs of a missing
# instance must not act on the running demo-9b instance.
test_stop_and_logs_never_resolve_by_slug() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status ref ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home"
  for ref in demo-9b-mtp org/demo-9b-mtp; do
    status=0
    out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$DEMO_INSTANCES" FAKE_NAMES="$DEMO_NAMES" \
      FAKE_DOCKER_INSPECT='org/demo-9b' FAKE_DOCKER_STOP_FILE="${tmp}/stops" "$SPARK" stop "$ref" 2>&1) || status=$?
    [[ "$status" != "0" && "$out" == *"No running instance matches '${ref}'"* ]] || ok=1
    [[ "$out" == *"demo-9b (spark-vllm-demo-9b)"* && "$out" == *"demo-9b-kv8 (spark-vllm-demo-9b-kv8)"* ]] || ok=1
    [[ "$out" != *"Stopped"* ]] || ok=1
    status=0
    out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$DEMO_INSTANCES" FAKE_NAMES="$DEMO_NAMES" \
      FAKE_DOCKER_INSPECT='org/demo-9b' FAKE_DOCKER_LOGS_FILE="${tmp}/logs" "$SPARK" logs "$ref" 2>&1) || status=$?
    [[ "$status" != "0" && "$out" == *"No running instance matches '${ref}'"* ]] || ok=1
  done
  [[ ! -s "${tmp}/stops" && ! -s "${tmp}/logs" ]] || ok=1
  [[ "$ok" == "0" ]] || { printf '%s\n' "$out" >&2; cat "${tmp}/stops" "${tmp}/logs" >&2 2>/dev/null || true; }
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_stop_and_logs_resolve_exact_refs() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status=0 ok=0 legacy
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home"
  run_demo() {
    HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="${managed:-$DEMO_INSTANCES}" \
      FAKE_NAMES="${names:-$DEMO_NAMES}" FAKE_DOCKER_STOP_FILE="${tmp}/stops" \
      FAKE_DOCKER_LOGS=log-line FAKE_DOCKER_LOGS_FILE="${tmp}/logs" "$SPARK" "$@" 2>&1
  }
  # Exact instance name.
  run_demo stop demo-9b-kv8 >/dev/null || ok=1
  grep -Eq '^stop spark-vllm-demo-9b-kv8$' "${tmp}/stops" || ok=1
  ! grep -Eq ' spark-vllm-demo-9b$' "${tmp}/stops" || ok=1
  : > "${tmp}/stops"
  # Exact container name.
  run_demo stop spark-vllm-demo-9b >/dev/null || ok=1
  grep -Eq '^stop spark-vllm-demo-9b$' "${tmp}/stops" || ok=1
  ! grep -q 'kv8' "${tmp}/stops" || ok=1
  : > "${tmp}/stops"
  run_demo logs demo-9b-kv8 >/dev/null || ok=1
  grep -Eq '^logs spark-vllm-demo-9b-kv8$' "${tmp}/logs" || ok=1
  # Ambiguous model id lists the instances and stops nothing.
  out=$(run_demo stop org/demo-9b) && ok=1
  [[ "$out" == *"several running instances"* && "$out" == *"demo-9b-kv8 (spark-vllm-demo-9b-kv8)"* ]] || ok=1
  [[ ! -s "${tmp}/stops" ]] || ok=1
  # A model id with one running instance.
  managed='spark-vllm-demo-9b-kv8\torg/demo-9b\t8001\t10\t5\t5\tdemo-9b-kv8\n' run_demo stop org/demo-9b >/dev/null || ok=1
  grep -Eq '^stop spark-vllm-demo-9b-kv8$' "${tmp}/stops" || ok=1
  : > "${tmp}/stops"; : > "${tmp}/logs"
  # Legacy unlabeled default container: its exact model id.
  legacy='spark-vllm-qwen3.8-27b\tQwen/Qwen3.8-27B-FP8\t8000\t10\t5\t5\n'
  managed="$legacy" names='spark-vllm-qwen3.8-27b\n' run_demo logs Qwen/Qwen3.8-27B-FP8 >/dev/null || ok=1
  grep -Eq '^logs spark-vllm-qwen3.8-27b$' "${tmp}/logs" || ok=1
  managed="$legacy" names='spark-vllm-qwen3.8-27b\n' run_demo stop Qwen/Qwen3.8-27B-FP8 >/dev/null || ok=1
  grep -Eq '^stop spark-vllm-qwen3.8-27b$' "${tmp}/stops" || ok=1
  : > "${tmp}/logs"
  # A crashed (exited) default container: logs by its exact model id label.
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_NAMES='spark-vllm-demo-9b\n' \
    FAKE_DOCKER_INSPECT=org/demo-9b FAKE_DOCKER_LOGS=log-line FAKE_DOCKER_LOGS_FILE="${tmp}/logs" "$SPARK" logs org/demo-9b 2>&1) || ok=1
  grep -Eq '^logs spark-vllm-demo-9b$' "${tmp}/logs" || ok=1
  unset -f run_demo
  [[ "$ok" == "0" ]] || { printf '%s\n' "$out" >&2; cat "${tmp}/stops" "${tmp}/logs" >&2 2>/dev/null || true; }
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_gateway_yaml_routes_named_instances() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin yaml main_block ok=0 main
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  for main in alpha-16k org/Alpha; do
    jq -n --arg main "$main" '{enabled:true, port:4000, main:{provider:"vllm", model:$main},
      providers:{vllm:{enabled:true, port:8000}}}' > "${tmp}/home/.config/spark/gateway.json"
    rm -f "${tmp}/home/.config/spark/litellm_config.yaml"
    HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$INSTANCES_OF_ALPHA" \
      "$SPARK" gateway start >/dev/null 2>&1 || true
    yaml=$(cat "${tmp}/home/.config/spark/litellm_config.yaml" 2>/dev/null || echo "")
    main_block=$(printf '%s\n' "$yaml" | awk '
      /model_name: "main"/ { found=1; next }
      found && /model_name:/ { exit }
      found { print }')
    [[ "$yaml" == *'model_name: "vllm/org/Alpha"'* && "$yaml" == *'model_name: "vllm/alpha-16k"'* ]] || ok=1
    [[ -z "$(printf '%s\n' "$yaml" | sed -n 's/.*model_name: "\([^"]*\)".*/\1/p' | sort | uniq -d)" ]] || ok=1
    if [[ "$main" == alpha-16k ]]; then
      [[ "$main_block" == *'api_base: "http://localhost:8001/v1"'* ]] || ok=1
    else
      # Configurations that store a model id keep targeting its default instance.
      [[ "$main_block" == *'api_base: "http://localhost:8000/v1"'* ]] || ok=1
    fi
    [[ "$main_block" == *'model: "openai/org/Alpha"'* ]] || ok=1
  done
  [[ "$ok" == "0" ]] || printf '%s\n' "$yaml" >&2
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

test_status_shows_instance_names_and_config() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output json ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home/.config/spark"
  printf '%s\n' '{"enabled":true,"port":4000,"providers":{"vllm":{"enabled":true}}}' > "${tmp}/home/.config/spark/gateway.json"
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_INFO_EXIT=0 FAKE_NAMES='spark-litellm\n' FAKE_MANAGED="$INSTANCES_OF_ALPHA" \
    FAKE_DOCKER_CMD_JSON='["org/Alpha","--max-model-len","16384","--max-num-seqs","5","--kv-cache-dtype","fp8"]' \
    FAKE_LITELLM_MODELS='{"data":[{"id":"vllm/org/Alpha"},{"id":"vllm/alpha-16k"}]}' \
    "$SPARK" status 2>&1) || true
  [[ "$output" == *"alpha-16k"* && "$output" == *"Model:   org/Alpha · kv8 · c5 · 16k"* ]] || ok=1
  [[ "$output" == *"model vllm/alpha-16k · routed"* && "$output" == *"model vllm/org/Alpha · routed"* ]] || ok=1
  json=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_DOCKER_INFO_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_MANAGED="$INSTANCES_OF_ALPHA" \
    FAKE_DOCKER_CMD_JSON='["org/Alpha","--max-model-len","16384","--max-num-seqs","5","--kv-cache-dtype","fp8"]' \
    FAKE_LITELLM_MODELS='{"data":[{"id":"vllm/org/Alpha"},{"id":"vllm/alpha-16k"}]}' \
    "$SPARK" status --json 2>/dev/null) || true
  printf '%s' "$json" | jq -e '
    ([.models[] | select(.instance == "alpha-16k" and .model == "org/Alpha" and .gateway_model == "vllm/alpha-16k"
      and .container == "spark-vllm-alpha-16k" and .config == "kv8 · c5 · 16k")] | length == 1) and
    ([.models[] | select(.instance == "alpha" and .gateway_model == "vllm/org/Alpha")] | length == 1)
  ' >/dev/null || ok=1
  [[ "$ok" == "0" ]] || printf '%s\n%s\n' "$output" "$json" >&2
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}
test_missing_model_no_pull_errors() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home"

  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Missing --no-pull </dev/null 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [[ "$status" -ne 0 ]] && [[ "$output" == *"not found in HF cache"* ]]
}

test_missing_model_dry_run_errors() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home"

  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Missing --dry-run </dev/null 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [[ "$status" -ne 0 ]] && [[ "$output" == *"not found in HF cache"* ]]
}

test_autopull_fits_downloads_and_starts() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output status weights
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home"

  set +e
  output=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_ASSUME_INTERACTIVE=1 SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Qwen/Qwen3-30B 2>&1)
  status=$?
  weights="${tmp}/home/.cache/huggingface/hub/models--Qwen--Qwen3-30B/snapshots/1/model-00001-of-00001.safetensors"
  local downloaded=0; [[ -f "$weights" ]] && downloaded=1
  set -e
  rm -rf "$tmp"

  [[ "$status" -eq 0 ]] &&
    [[ "$output" == *"not downloaded"* ]] &&
    [[ "$output" == *"Model fits"* ]] &&
    [[ "$output" == *"started"* ]] &&
    [[ "$downloaded" -eq 1 ]]
}

test_autopull_no_fit_download_only() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"
  make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home"

  # A live 100 GB model leaves no room; answer "y" to download anyway (without starting).
  set +e
  output=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_ASSUME_INTERACTIVE=1 SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    FAKE_MANAGED='spark-vllm-big\torg/big\t8000\t100.0\t80.0\t20.0\n' \
    "$SPARK" run Qwen/Qwen3-30B 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"

  [[ "$status" -eq 0 ]] &&
    [[ "$output" == *"Not enough memory"* ]] &&
    [[ "$output" == *"won't help"* ]] &&
    [[ "$output" == *"Downloaded Qwen/Qwen3-30B"* ]] &&
    [[ "$output" != *"started"* ]]
}

TWO_MODELS='spark-vllm-a\torg/Alpha\t8000\t40.0\t30.0\t10.0\nspark-vllm-b\torg/Beta\t8001\t60.0\t55.0\t5.0\n'

test_stop_specific_model() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home"
  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$TWO_MODELS" \
    "$SPARK" stop org/Beta 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] && [[ "$output" == *"Stopped spark-vllm-b"* ]] && [[ "$output" != *"spark-vllm-a"* ]]
}

test_stop_all() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home"
  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$TWO_MODELS" \
    "$SPARK" stop --all 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] && [[ "$output" == *"spark-vllm-a"* ]] && [[ "$output" == *"spark-vllm-b"* ]]
}

test_down_stops_models_and_gateway() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out stops status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_NAMES='spark-litellm\n' \
    FAKE_MANAGED="$TWO_MODELS" FAKE_DOCKER_STOP_FILE="${tmp}/stops" \
    "$SPARK" down 2>&1)
  status=$?
  set -e
  stops=$(cat "${tmp}/stops" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] && [[ "$stops" == *"spark-litellm"* ]] &&
    [[ "$stops" == *"spark-vllm-a"* ]] && [[ "$stops" == *"spark-vllm-b"* ]] &&
    [[ "$out" == *"Spark services stopped"* ]]
}

test_stop_ambiguous_requires_target() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home"
  set +e
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_MANAGED="$TWO_MODELS" \
    "$SPARK" stop 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] && [[ "$output" == *"Multiple models running"* ]]
}

test_status_renders_served_models() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home/.config/spark"
  printf '%s\n' '{"enabled":true,"port":4000,"providers":{"vllm":{"enabled":true}}}' > "${tmp}/home/.config/spark/gateway.json"
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_INFO_EXIT=0 FAKE_NAMES='spark-litellm\n' FAKE_MANAGED="$TWO_MODELS" \
    FAKE_LITELLM_MODELS='{"data":[{"id":"vllm/org/Alpha"},{"id":"vllm/org/Beta"}]}' \
    "$SPARK" status 2>&1)
  rm -rf "$tmp"
  [[ "$output" == *"Served models"* ]] &&
    [[ "$output" == *"org/Alpha"* ]] &&
    [[ "$output" == *"ready"* ]] &&
    [[ "$output" == *"Direct:  http://localhost:8000/v1"* ]] &&
    [[ "$output" == *"Gateway: http://localhost:4000/v1 · model vllm/org/Alpha · routed"* ]] &&
    [[ "$output" == *"Memory:"* && "$output" == *"GB weights"* && "$output" == *"GB KV cache"* ]] &&
    [[ "$output" == *"Capacity:"* ]] &&
    [[ "$output" == *"GB allocatable"* ]] &&
    [[ "$output" != *"Agent workspace"* ]] &&
    [[ "$output" != *"Workspace compose"* ]] &&
    [[ "$output" != *"Tailscale"* ]] &&
    [[ "$output" != *"HF cache"* ]] &&
    [[ "$output" != *"Next steps"* ]]
}

test_status_json_quiet_and_exit_codes() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin json unhealthy_json quiet_out bad_out good_status bad_status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  printf '%s\n' '{"enabled":true,"port":4000,"providers":{"vllm":{"enabled":true}}}' > "${tmp}/home/.config/spark/gateway.json"
  json=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_DOCKER_INFO_EXIT=0 \
    FAKE_NAMES='spark-litellm\n' FAKE_MANAGED="$TWO_MODELS" \
    FAKE_LITELLM_MODELS='{"data":[{"id":"vllm/org/Alpha"},{"id":"vllm/org/Beta"}]}' "$SPARK" status --json)
  set +e
  quiet_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_DOCKER_INFO_EXIT=0 \
    FAKE_NAMES='spark-litellm\n' FAKE_MANAGED="$TWO_MODELS" \
    FAKE_LITELLM_MODELS='{"data":[{"id":"vllm/org/Alpha"},{"id":"vllm/org/Beta"}]}' "$SPARK" status --quiet 2>&1)
  good_status=$?
  bad_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_DOCKER_INFO_EXIT=0 FAKE_VLLM_READY=0 \
    FAKE_NAMES='spark-litellm\n' FAKE_MANAGED="$TWO_MODELS" "$SPARK" status --quiet 2>&1)
  bad_status=$?
  unhealthy_json=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_DOCKER_INFO_EXIT=0 FAKE_VLLM_READY=0 \
    FAKE_STARTED_AT=2020-01-01T00:00:00Z FAKE_NAMES='spark-litellm\n' FAKE_MANAGED="$TWO_MODELS" \
    "$SPARK" status --json 2>/dev/null)
  set -e
  rm -rf "$tmp"
  printf '%s' "$json" | jq -e '
    .ok == true and .gateway.state == "ready" and
    ([.models[] | select(.state == "ready" and .gateway_model == "vllm/org/Alpha" and .gateway_routed == true)] | length == 1)
  ' >/dev/null &&
    printf '%s' "$unhealthy_json" | jq -e '.ok == false and ([.models[] | select(.state == "unhealthy")] | length == 2)' >/dev/null &&
    [[ "$good_status" -eq 0 && -z "$quiet_out" ]] &&
    [[ "$bad_status" -ne 0 && -z "$bad_out" ]]
}

test_dashboard_web_once_writes_product_ui() {
  local tmp fake_bin out html
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  printf '%s\n' '{"enabled":true,"port":4000,"providers":{"vllm":{"enabled":true}}}' > "${tmp}/home/.config/spark/gateway.json"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_TOTAL_MEM_GB=121 \
    FAKE_MANAGED="$TWO_MODELS" FAKE_NAMES='spark-litellm\n' "$SPARK" dashboard --once 2>&1)
  html=$(cat "${tmp}/home/.config/spark/dashboard/index.html" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$out" == *"Dashboard written:"* ]] &&
    [[ "$html" == *"spark dashboard"* ]] &&
    [[ "$html" == *"private agent stack"* ]] &&
    [[ "$html" == *"Setup"* ]] &&
    [[ "$html" == *"Services"* ]] &&
    [[ "$html" == *"Models"* ]] &&
    [[ "$html" == *"Agent workspace"* ]] &&
    [[ "$html" == *"Next steps"* ]]
}

test_dashboard_terminal_still_renders_snapshot() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  printf '%s\n' '{"enabled":true,"port":4000,"providers":{"vllm":{"enabled":true}}}' > "${tmp}/home/.config/spark/gateway.json"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_TOTAL_MEM_GB=121 \
    FAKE_MANAGED="$TWO_MODELS" FAKE_NAMES='spark-litellm\n' "$SPARK" dashboard --terminal --no-clear 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"spark dashboard"* ]] &&
    [[ "$out" == *"Setup"* ]] &&
    [[ "$out" == *"Services"* ]] &&
    [[ "$out" == *"Models"* ]] &&
    [[ "$out" == *"Agent workspace"* ]] &&
    [[ "$out" == *"Next steps"* ]]
}

test_gateway_add_remove_provider() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin add_out rm_out enabled disabled
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  cat > "${tmp}/home/.config/spark/gateway.json" <<'EOF'
{ "enabled": true, "port": 4000, "providers": {
  "vllm": { "enabled": true, "port": 8000 }, "openrouter": { "enabled": false },
  "ollama": { "enabled": false }, "zen": { "enabled": false }, "together": { "enabled": false } } }
EOF
  # ollama needs no API key, so add/remove are non-interactive.
  add_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" gateway add ollama 2>&1)
  enabled=$(jq -r '.providers.ollama.enabled' "${tmp}/home/.config/spark/gateway.json")
  rm_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" gateway remove ollama 2>&1)
  disabled=$(jq -r '.providers.ollama.enabled' "${tmp}/home/.config/spark/gateway.json")
  rm -rf "$tmp"
  [[ "$add_out" == *"Enabled ollama"* ]] && [[ "$enabled" == "true" ]] &&
    [[ "$rm_out" == *"Disabled ollama"* ]] && [[ "$disabled" == "false" ]]
}

test_run_main_publishes_alias_target() {
  local tmp fake_bin output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  printf '%s\n' '{"fast":{"kind":"guided","backend":"ollama","model":"qwen3:30b","run_args":[]}}' \
    > "${tmp}/home/.config/spark/aliases.json"
  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama SPARK_ACCEL=cpu \
    FAKE_NAMES='spark-litellm\n' bash -c '
      source "$1"
      gateway_load_config() { printf "%s\n" "{\"enabled\":true}"; }
      run_backend_ollama() { printf "run:%s\n" "$model"; }
      gateway_set_main_model() { printf "main:%s:%s\n" "$1" "$2"; }
      gateway_sync() { printf "restart\n"; }
      gateway_model_routed() { return 0; }
      gateway_route_smoke() { return 0; }
      cmd_run fast --main
    ' _ "$SPARK" 2>&1)
  rm -rf "$tmp"
  [[ "$output" == *"run:qwen3:30b"* ]] &&
    [[ "$output" == *"main:ollama:qwen3:30b"* ]] &&
    [[ "$output" == *"restart"* ]]
}

test_run_main_reuses_ready_vllm_target() {
  local previous tmp fake_bin output status saved stops runs managed ok=0
  for previous in stale running; do
    tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
    mkdir -p "$tmp/home/.config/spark"
    printf '%s\n' '{"enabled":true,"port":4000,"main":{"provider":"vllm","model":"Org/Old"},"providers":{"vllm":{"enabled":true,"port":8000}}}' \
      > "$tmp/home/.config/spark/gateway.json"
    managed='spark-vllm-next\tOrg/Next\t8007\t20\t10\t10\n'
    [[ "$previous" != "running" ]] || managed+='spark-vllm-old\tOrg/Old\t8000\t20\t10\t10\n'
    status=0
    output=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_MANAGED="$managed" FAKE_NAMES='spark-litellm\n' \
      FAKE_DOCKER_STOP_FILE="$tmp/stops.log" FAKE_DOCKER_ARGS_FILE="$tmp/runs.log" \
      "$SPARK" run Org/Next --main </dev/null 2>&1) || status=$?
    saved=$(jq -r '.main.model' "$tmp/home/.config/spark/gateway.json")
    stops=$(cat "$tmp/stops.log" 2>/dev/null || true)
    runs=$(cat "$tmp/runs.log" 2>/dev/null || true)
    [[ "$status" == "0" && "$saved" == "Org/Next" && "$output" == *"LiteLLM main now targets vllm/Org/Next"* \
      && "$stops" != *"spark-vllm"* && "$runs" != *"--gpus all"* ]] || ok=1
    [[ "$ok" == "0" ]] || printf '%s\n' "$output" >&2
    rm -rf "$tmp"
  done
  [[ "$ok" == "0" ]]
}

test_run_main_does_not_publish_unready_target() {
  local tmp fake_bin output status=0 saved stops
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  mkdir -p "$tmp/home/.config/spark"
  printf '%s\n' '{"enabled":true,"port":4000,"main":{"provider":"vllm","model":"Org/Old"},"providers":{"vllm":{"enabled":true,"port":8000}}}' \
    > "$tmp/home/.config/spark/gateway.json"
  output=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_VLLM_READY=0 \
    FAKE_MANAGED='spark-vllm-next\tOrg/Next\t8007\t20\t10\t10\n' \
    FAKE_DOCKER_STOP_FILE="$tmp/stops.log" \
    "$SPARK" run Org/Next --main </dev/null 2>&1) || status=$?
  saved=$(jq -r '.main.model' "$tmp/home/.config/spark/gateway.json")
  stops=$(cat "$tmp/stops.log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$status" != "0" && "$saved" == "Org/Old" && "$stops" != *"spark-vllm"* \
    && "$output" != *"LiteLLM main now targets"* ]]
}

test_run_main_replaces_current_vllm_main() {
  local out
  out=$(bash -c '
    source "$1"
    BACKEND=vllm
    model=Org/New
    GATEWAY_CONTAINER=spark-litellm
    gateway_load_config() { printf "%s\n" '"'"'{"enabled":true,"main":{"provider":"vllm","model":"Org/Old"}}'"'"'; }
    docker() { [[ "$*" == "ps --format {{.Names}}" ]] && printf "spark-litellm\n"; }
    list_managed_containers() { printf "spark-old\tOrg/Old\t8000\t80\n"; }
    alias_capture_definition() { printf "captured-old\n"; }
    stop_one_container() { printf "stop:%s\n" "$1"; }
    run_backend_vllm() { printf "launch:%s\n" "$model"; }
    run_publish_main() { printf "publish:%s\n" "$1"; }
    run_main_replacement_vllm Org/New
  ' _ "$SPARK")
  [[ "$out" == *"stop:spark-old"* ]] &&
    [[ "$out" == *"launch:Org/New"* ]] &&
    [[ "$out" == *"publish:Org/New"* ]] &&
    [[ "$out" != *"Rollback"* ]]
}

test_run_main_checks_capacity_after_stopping_current_main() {
  local out
  out=$(bash -c '
    source "$1"
    BACKEND=vllm
    GATEWAY_CONTAINER=spark-litellm
    sequence=""
    gateway_load_config() { printf "%s\n" '\''{"enabled":true,"main":{"provider":"vllm","model":"Org/Old"}}'\''; }
    docker() { [[ "$*" == "ps --format {{.Names}}" ]] && printf "spark-litellm\n"; }
    list_managed_containers() { printf "spark-old\tOrg/Old\t8000\t80\n"; }
    alias_capture_definition() { printf "captured-old\n"; }
    stop_one_container() { sequence="${sequence}stop "; }
    run_backend_vllm() {
      [[ "$sequence" == "stop " ]] || { printf "capacity-before-stop\n"; return 1; }
      sequence="${sequence}capacity "
      printf "capacity-after-stop\n"
    }
    run_publish_main() { printf "publish:%s\n" "$1"; }
    run_main_replacement_vllm Org/New
  ' _ "$SPARK")
  [[ "$out" == *"capacity-after-stop"* ]] &&
    [[ "$out" != *"capacity-before-stop"* ]]
}
test_run_main_failure_offers_and_accepts_rollback() {
  local out status
  set +e
  out=$(bash -c '
    source "$1"
    BACKEND=vllm
    GATEWAY_CONTAINER=spark-litellm
    gateway_load_config() { printf "%s\n" '"'"'{"enabled":true,"main":{"provider":"vllm","model":"Org/Old"}}'"'"'; }
    docker() { [[ "$*" == "ps --format {{.Names}}" ]] && printf "spark-litellm\n"; }
    list_managed_containers() { printf "spark-old\tOrg/Old\t8000\t80\n"; }
    alias_capture_definition() { printf "captured-old\n"; }
    stop_one_container() { printf "stop:%s\n" "$1"; }
    run_backend_vllm() { printf "launch-new\n"; return 1; }
    run_captured_vllm_definition() { printf "rollback:%s\n" "$2"; }
    gateway_save_config() { printf "restore-config\n"; }
    gateway_restart() { printf "gateway-restart\n"; }
    is_interactive() { return 0; }
    confirm_rollback_main() { printf "Rollback previous main model? [Y/n]\n"; return 0; }
    run_main_replacement_vllm Org/New
  ' _ "$SPARK" 2>&1)
  status=$?
  set -e
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Rollback previous main model? [Y/n]"* ]] &&
    [[ "$out" == *"rollback:main rollback"* ]] &&
    [[ "$out" == *"restore-config"* ]] &&
    [[ "$out" == *"The previous main model was restored"* ]]
}

test_run_main_failure_can_decline_rollback() {
  local out status
  set +e
  out=$(bash -c '
    source "$1"
    BACKEND=vllm
    GATEWAY_CONTAINER=spark-litellm
    gateway_load_config() { printf "%s\n" '"'"'{"enabled":true,"main":{"provider":"vllm","model":"Org/Old"}}'"'"'; }
    docker() { [[ "$*" == "ps --format {{.Names}}" ]] && printf "spark-litellm\n"; }
    list_managed_containers() { printf "spark-old\tOrg/Old\t8000\t80\n"; }
    alias_capture_definition() { printf "captured-old\n"; }
    stop_one_container() { printf "stop:%s\n" "$1"; }
    run_backend_vllm() { return 1; }
    run_captured_vllm_definition() { printf "unexpected-rollback\n"; }
    is_interactive() { return 0; }
    confirm_rollback_main() { return 1; }
    run_main_replacement_vllm Org/New
  ' _ "$SPARK" 2>&1)
  status=$?
  set -e
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"remains stopped"* ]] &&
    [[ "$out" != *"unexpected-rollback"* ]]
}

# --- Platform / accelerator detection ---
test_detect_metal_on_apple_silicon() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(env -u SPARK_ACCEL -u SPARK_BACKEND HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_OS_OVERRIDE=Darwin SPARK_ARCH_OVERRIDE=arm64 FAKE_NVIDIA_SMI_EXIT=1 \
    "$SPARK" __detect 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"accel=metal"* ]] && [[ "$out" == *"backend=ollama"* ]]
}

test_detect_cuda_unified_on_arm_nvidia() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(env -u SPARK_ACCEL -u SPARK_BACKEND HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 FAKE_NVIDIA_SMI_EXIT=0 \
    "$SPARK" __detect 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"accel=cuda-unified"* ]] && [[ "$out" == *"backend=vllm"* ]]
}

test_detect_cuda_discrete_on_x86_nvidia() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(env -u SPARK_ACCEL -u SPARK_BACKEND HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=x86_64 FAKE_NVIDIA_SMI_EXIT=0 FAKE_VRAM_MIB=24576 \
    "$SPARK" __detect 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"accel=cuda-discrete"* ]] && [[ "$out" == *"backend=vllm"* ]]
}

test_detect_cpu_without_gpu() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(env -u SPARK_ACCEL -u SPARK_BACKEND HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=x86_64 FAKE_NVIDIA_SMI_EXIT=1 \
    "$SPARK" __detect 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"accel=cpu"* ]] && [[ "$out" == *"backend=ollama"* ]]
}

test_discrete_uses_vram_pool() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Small" '{ "model_type":"qwen3", "max_position_embeddings":4096 }'
  # Discrete GPU: pool is VRAM (24576 MiB → 24 GB), reserve is a small headroom.
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ACCEL=cuda-discrete \
    FAKE_NVIDIA_SMI_EXIT=0 FAKE_VRAM_MIB=24576 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Small --dry-run 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"24 GB VRAM"* ]] && [[ "$out" == *"headroom"* ]]
}

# --- Ollama backend ---
test_ollama_dry_run_plans_pull() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama \
    "$SPARK" run qwen3:30b --dry-run 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"ollama pull qwen3:30b"* ]] &&
    [[ "$out" == *"ollama_chat/qwen3:30b"* ]] &&
    [[ "$out" == *"(ollama)"* ]] &&
    [[ "$out" != *"docker run"* ]]
}

test_ollama_run_pulls_and_enables_gateway() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out pulls cfg
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama SPARK_TOTAL_MEM_GB=121 \
    FAKE_OLLAMA_UP=1 FAKE_OLLAMA_PULL_FILE="${tmp}/pulls.txt" \
    "$SPARK" run qwen3:30b 2>&1)
  pulls=$(cat "${tmp}/pulls.txt" 2>/dev/null || echo "")
  cfg=$(jq -r '.providers.ollama.enabled' "${tmp}/home/.config/spark/gateway.json" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$pulls" == *"qwen3:30b"* ]] && [[ "$cfg" == "true" ]] && [[ "$out" == *"Model: ollama_chat/"* ]]
}

# --- spark setup --host (local setup; --check goes straight to local in non-TTY) ---
test_host_check_ollama_ready() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  printf '{"enabled":true,"auth":{"storage":"virtual-keys","client_hash":"%064d"}}\n' 1 > "${tmp}/home/.config/spark/gateway.json"
  chmod 600 "${tmp}/home/.config/spark/gateway.json"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama SPARK_ACCEL=metal \
    SPARK_OS_OVERRIDE=Darwin FAKE_OLLAMA_UP=1 FAKE_DOCKER_INFO_EXIT=0 \
    "$SPARK" setup --check </dev/null 2>&1) || true
  rm -rf "$tmp"
  [[ "$out" == *"backend ollama"* ]] && [[ "$out" == *"Ollama: installed"* ]] &&
    [[ "$out" == *"ready to serve"* ]]
}

test_host_check_vllm_no_gpu() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_OS_OVERRIDE=Linux FAKE_NVIDIA_SMI_EXIT=1 \
    "$SPARK" setup --check </dev/null 2>&1) || true
  rm -rf "$tmp"
  [[ "$out" == *"backend vllm"* ]] && [[ "$out" == *"No NVIDIA GPU detected"* ]] &&
    [[ "$out" == *"incomplete"* ]]
}

# --- Host OS hardening (swap + earlyoom RAM-pressure trigger + control-plane protection) ---
test_host_check_hardening_missing() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_OS_OVERRIDE=Linux "$SPARK" setup --check </dev/null 2>&1) || true
  rm -rf "$tmp"
  [[ "$out" == *"early-OOM not active"* ]] && [[ "$out" == *"not fully protected"* ]]
}

test_host_check_hardening_present() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  printf 'EARLYOOM_ARGS="-m 5 -s 100"\n' > "${tmp}/earlyoom.conf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${fake_bin}/earlyoom"; chmod +x "${fake_bin}/earlyoom"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_OS_OVERRIDE=Linux FAKE_EARLYOOM_ACTIVE=0 FAKE_SWAP_TOTAL_GB=64 FAKE_SWAPPINESS=10 \
    FAKE_SSHD_MEMORYMIN=536870912 FAKE_SSHD_OOMSCORE=-1000 \
    EARLYOOM_DEFAULT_FILE="${tmp}/earlyoom.conf" \
    "$SPARK" setup --check </dev/null 2>&1) || true
  rm -rf "$tmp"
  [[ "$out" == *"earlyoom active (-m 5% -s 100%"* ]] && [[ "$out" == *"control-plane: OOM-protected"* ]] &&
    [[ "$out" == *"swappiness=10"* ]] && [[ "$out" != *"early-OOM not active"* ]] &&
    [[ "$out" != *"not fully protected"* ]] && [[ "$out" != *"Swap too small"* ]]
}

test_earlyoom_rejects_swap_gated_configuration() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  printf 'EARLYOOM_ARGS="-m 5 -s 10"\n' > "${tmp}/earlyoom.conf"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${fake_bin}/earlyoom"; chmod +x "${fake_bin}/earlyoom"

  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_OS_OVERRIDE=Linux FAKE_EARLYOOM_ACTIVE=0 EARLYOOM_DEFAULT_FILE="${tmp}/earlyoom.conf" \
    "$SPARK" setup --check </dev/null 2>&1 || true)
  rm -rf "$tmp"

  [[ "$out" == *"earlyoom not at -m 5% -s 100%"* ]] &&
    [[ "$out" == *"found '-m 5 -s 10'"* ]]
}

test_swap_repairs_failed_systemd_sysctl() {
  local tmp fake_bin sudo_log output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  sudo_log="${tmp}/sudo.log"

  output=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_OS_OVERRIDE=Linux FAKE_SWAP_TOTAL_GB=64 FAKE_SWAPPINESS=10 \
    FAKE_SYSTEMD_SYSCTL_FAILED=0 FAKE_SUDO_LOG="$sudo_log" \
    bash -c 'source "$1"; SETUP_TARGET=local; step_swap_ensure 1 0' _ "$SPARK" 2>&1)
  sudo_log=$(cat "$sudo_log" 2>/dev/null || true)
  rm -rf "$tmp"

  [[ "$output" == *"Swap: on"* ]] &&
    [[ "$sudo_log" == *"install /etc/sysctl.d/99-spark.conf: vm.swappiness=10"* ]] &&
    [[ "$sudo_log" == *"systemctl restart systemd-sysctl.service"* ]]
}

# Swap is reconciled by TOTAL active swap: ≥ target → no-op (no extra file); < target → flags it.
test_swap_reconcile_by_total() {
  local tmp fake_bin enough small
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  enough=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_OS_OVERRIDE=Linux FAKE_SWAP_TOTAL_GB=80 FAKE_SWAPPINESS=10 \
    "$SPARK" setup --check </dev/null 2>&1 || true)
  small=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_OS_OVERRIDE=Linux FAKE_SWAP_TOTAL_GB=16 FAKE_SWAPPINESS=10 \
    "$SPARK" setup --check </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$enough" == *"Swap: on (81920MiB total)"* ]] && [[ "$enough" != *"Swap too small"* ]] &&
    [[ "$small" == *"Swap too small"* ]]
}

run_swap_step_fixture() {
  local fake_bin="$1" home="$2" auto_yes="${3:-1}" check_only="${4:-0}"
  export FAKE_SWAP_TOTAL_MIB FAKE_SWAP_TOTAL_MIB_FILE FAKE_SWAP_TOTAL_GB FAKE_SWAP_TOTAL_GB_FILE
  export FAKE_SWAPFILE_SIZE_MIB FAKE_SWAPFILE_SIZE_MIB_FILE FAKE_SWAP_ON FAKE_SWAP_ON_FILE
  export FAKE_SWAPFILE_USED_MIB FAKE_SWAPFILE_USED_MIB_FILE FAKE_SWAP_USED_MIB FAKE_SWAP_USED_MIB_FILE
  export FAKE_SWAP_USED_GB FAKE_SWAP_USED_GB_FILE FAKE_SWAPPINESS FAKE_SWAPPINESS_FILE FAKE_SUDO_LOG
  HOME="$home" PATH="${fake_bin}:$PATH" bash -c '
    script="$1"; auto_yes="$2"; check_only="$3"
    source "$script"
    SETUP_TARGET=local
    SETUP_FAILED=()
    SETUP_SKIPPED=()
    SUDO_PW=""
    SUDO_READY=0
    step_swap_ensure "$auto_yes" "$check_only"
    printf "failed=%s skipped=%s\n" "${#SETUP_FAILED[@]}" "${#SETUP_SKIPPED[@]}"
  ' _ "$SPARK" "$auto_yes" "$check_only" 2>&1
}

test_swap_ready_no_mutation() {
  local tmp fake_bin out log
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; log="${tmp}/sudo.log"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_SWAP_TOTAL_MIB=65536 FAKE_SWAPPINESS=10 FAKE_SUDO_LOG="$log" \
    run_swap_step_fixture "$fake_bin" "${tmp}/home")
  [[ ! -s "$log" ]] || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  [[ "$out" == *"Swap: on (65536MiB total)"* ]] && [[ "$out" == *"failed=0"* ]]
}

test_swap_swapon_wins_when_free_reports_zero() {
  local tmp fake_bin setup_out doctor_out log
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; log="${tmp}/sudo.log"
  setup_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_SWAP_TOTAL_MIB=0 FAKE_SWAP_ON=1 FAKE_SWAPFILE_SIZE_MIB=131072 FAKE_SWAPFILE_USED_MIB=0 \
    FAKE_SWAPPINESS=10 FAKE_SUDO_LOG="$log" \
    run_swap_step_fixture "$fake_bin" "${tmp}/home")
  [[ ! -s "$log" ]] || { rm -rf "$tmp"; return 1; }
  doctor_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_OS_OVERRIDE=Linux FAKE_SWAP_TOTAL_MIB=0 FAKE_SWAP_ON=1 FAKE_SWAPFILE_SIZE_MIB=131072 \
    FAKE_SWAPFILE_USED_MIB=0 FAKE_SWAPPINESS=10 "$SPARK" doctor --verbose 2>&1 || true)
  rm -rf "$tmp"
  [[ "$setup_out" == *"Swap: on (131072MiB total) via swapon (free=0MiB)"* ]] &&
    [[ "$setup_out" == *"failed=0"* ]] &&
    [[ "$doctor_out" == *"Swap and swappiness"* ]] &&
    [[ "$doctor_out" == *"131072 MiB via swapon (free=0MiB)"* ]] &&
    [[ "$doctor_out" != *"target ≥"* ]]
}

test_swap_wrong_swappiness_reconciles() {
  local tmp fake_bin out log sw_file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; log="${tmp}/sudo.log"; sw_file="${tmp}/swappiness"
  printf '60\n' > "$sw_file"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_SWAP_TOTAL_MIB=65536 FAKE_SWAPPINESS_FILE="$sw_file" FAKE_SUDO_LOG="$log" \
    run_swap_step_fixture "$fake_bin" "${tmp}/home")
  [[ "$(cat "$sw_file")" == "10" ]] || { rm -rf "$tmp"; return 1; }
  [[ "$(cat "$log")" != *"/swapfile.spark"* ]] || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  [[ "$out" == *"Swap: on (65536MiB total)"* ]] && [[ "$out" == *"swappiness=10"* ]] && [[ "$out" == *"failed=0"* ]]
}

test_swap_missing_file_creates_topup() {
  local tmp fake_bin out total_file size_file on_file used_file sw_file log
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  total_file="${tmp}/swap-total"; size_file="${tmp}/swap-size"; on_file="${tmp}/swap-on"; used_file="${tmp}/swap-used"; sw_file="${tmp}/swappiness"; log="${tmp}/sudo.log"
  printf '16384\n' > "$total_file"; printf '0\n' > "$size_file"; printf '0\n' > "$on_file"; printf '0\n' > "$used_file"; printf '10\n' > "$sw_file"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_SWAP_TOTAL_MIB_FILE="$total_file" FAKE_SWAPFILE_SIZE_MIB_FILE="$size_file" FAKE_SWAP_ON_FILE="$on_file" \
    FAKE_SWAPFILE_USED_MIB_FILE="$used_file" FAKE_SWAPPINESS_FILE="$sw_file" FAKE_SUDO_LOG="$log" \
    run_swap_step_fixture "$fake_bin" "${tmp}/home")
  [[ "$(cat "$total_file")" == "65536" && "$(cat "$size_file")" == "49152" && "$(cat "$on_file")" == "1" ]] || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  [[ "$out" == *"Swap: on (65536MiB total)"* ]] && [[ "$out" == *"failed=0"* ]]
}

test_swap_existing_inactive_file_activates() {
  local tmp fake_bin out total_file size_file on_file used_file sw_file log
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  total_file="${tmp}/swap-total"; size_file="${tmp}/swap-size"; on_file="${tmp}/swap-on"; used_file="${tmp}/swap-used"; sw_file="${tmp}/swappiness"; log="${tmp}/sudo.log"
  printf '16384\n' > "$total_file"; printf '49152\n' > "$size_file"; printf '0\n' > "$on_file"; printf '0\n' > "$used_file"; printf '10\n' > "$sw_file"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_SWAP_TOTAL_MIB_FILE="$total_file" FAKE_SWAPFILE_SIZE_MIB_FILE="$size_file" FAKE_SWAP_ON_FILE="$on_file" \
    FAKE_SWAPFILE_USED_MIB_FILE="$used_file" FAKE_SWAPPINESS_FILE="$sw_file" FAKE_SUDO_LOG="$log" \
    run_swap_step_fixture "$fake_bin" "${tmp}/home")
  [[ "$(cat "$total_file")" == "65536" && "$(cat "$on_file")" == "1" && "$(cat "$log")" != *"fallocate"* ]] || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  [[ "$out" == *"Swap: on (65536MiB total)"* ]] && [[ "$out" == *"failed=0"* ]]
}

test_swap_active_unused_wrong_size_recreates() {
  local tmp fake_bin out total_file size_file on_file used_file sw_file log
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  total_file="${tmp}/swap-total"; size_file="${tmp}/swap-size"; on_file="${tmp}/swap-on"; used_file="${tmp}/swap-used"; sw_file="${tmp}/swappiness"; log="${tmp}/sudo.log"
  printf '32768\n' > "$total_file"; printf '16384\n' > "$size_file"; printf '1\n' > "$on_file"; printf '0\n' > "$used_file"; printf '10\n' > "$sw_file"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_SWAP_TOTAL_MIB_FILE="$total_file" FAKE_SWAPFILE_SIZE_MIB_FILE="$size_file" FAKE_SWAP_ON_FILE="$on_file" \
    FAKE_SWAPFILE_USED_MIB_FILE="$used_file" FAKE_SWAPPINESS_FILE="$sw_file" FAKE_SUDO_LOG="$log" \
    run_swap_step_fixture "$fake_bin" "${tmp}/home")
  [[ "$(cat "$total_file")" == "65536" && "$(cat "$size_file")" == "49152" && "$(cat "$log")" == *"swapoff"* ]] || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  [[ "$out" == *"Swap: on (65536MiB total)"* ]] && [[ "$out" == *"failed=0"* ]]
}

test_swap_active_used_wrong_size_fails_safely() {
  local tmp fake_bin out total_file size_file on_file used_file sw_file log
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  total_file="${tmp}/swap-total"; size_file="${tmp}/swap-size"; on_file="${tmp}/swap-on"; used_file="${tmp}/swap-used"; sw_file="${tmp}/swappiness"; log="${tmp}/sudo.log"
  printf '32768\n' > "$total_file"; printf '16384\n' > "$size_file"; printf '1\n' > "$on_file"; printf '1024\n' > "$used_file"; printf '10\n' > "$sw_file"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_SWAP_TOTAL_MIB_FILE="$total_file" FAKE_SWAPFILE_SIZE_MIB_FILE="$size_file" FAKE_SWAP_ON_FILE="$on_file" \
    FAKE_SWAPFILE_USED_MIB_FILE="$used_file" FAKE_SWAPPINESS_FILE="$sw_file" FAKE_SUDO_LOG="$log" \
    run_swap_step_fixture "$fake_bin" "${tmp}/home")
  [[ ! -s "$log" && "$(cat "$size_file")" == "16384" ]] || { rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
  [[ "$out" == *"Could not reconcile swap"* ]] && [[ "$out" == *"stop memory pressure"* ]] && [[ "$out" == *"failed=1"* ]]
}

test_setup_full_continues_after_swap_reconcile() {
  local tmp fake_bin out total_file size_file on_file used_file sw_file log status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  total_file="${tmp}/swap-total"; size_file="${tmp}/swap-size"; on_file="${tmp}/swap-on"; used_file="${tmp}/swap-used"; sw_file="${tmp}/swappiness"; log="${tmp}/sudo.log"
  printf '16384\n' > "$total_file"; printf '0\n' > "$size_file"; printf '0\n' > "$on_file"; printf '0\n' > "$used_file"; printf '10\n' > "$sw_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_SWAP_TOTAL_MIB_FILE="$total_file" FAKE_SWAPFILE_SIZE_MIB_FILE="$size_file" FAKE_SWAP_ON_FILE="$on_file" \
    FAKE_SWAPFILE_USED_MIB_FILE="$used_file" FAKE_SWAPPINESS_FILE="$sw_file" FAKE_SUDO_LOG="$log" \
    bash -c '
      script="$1"
      source "$script"
      run_setup_wizard() { step_swap_ensure 1 0; }
      cmd_setup_full_workspace() { echo "workspace reached"; }
      cmd_setup --yes --full
    ' _ "$SPARK" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] && [[ "$out" == *"workspace reached"* ]] && [[ "$out" != *"Workspace setup skipped"* ]]
}

# spark status shows a live block: host RAM/swap + per-model reserved/now/peak from the cgroup.
test_status_live_memory() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_TOTAL_MEM_GB=121 \
    FAKE_MANAGED="spark-vllm-q\tOrg/Q\t8000\t80.1\t71.2\t6.0\n" \
    FAKE_RAM_TOTAL_GB=121 FAKE_RAM_USED_GB=108 FAKE_RAM_AVAIL_GB=13 \
    FAKE_SWAP_TOTAL_GB=176 FAKE_SWAP_USED_GB=2 \
    FAKE_MEM_CURRENT=$((84 * 1073741824)) FAKE_MEM_PEAK=$((90 * 1073741824)) \
    "$SPARK" status 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Live:"* ]] && [[ "$out" == *"RAM 108/121 GB used"* ]] && [[ "$out" == *"swap 2/176 GB"* ]] &&
    [[ "$out" == *"80.1 GB reserved"* ]] && [[ "$out" == *"84.0 GB now"* ]] && [[ "$out" == *"90.0 GB peak"* ]]
}

# --- Unified setup wizard (host vs server picker, parity, bootstrap) ---
test_setup_picker_routes_to_host() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  # Pick [1] this machine; --check short-circuits the install prompts.
  out=$(printf '1\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama \
    SPARK_ACCEL=metal SPARK_OS_OVERRIDE=Darwin FAKE_OLLAMA_UP=1 FAKE_DOCKER_INFO_EXIT=0 \
    "$SPARK" setup --check 2>&1) || true
  rm -rf "$tmp"
  [[ "$out" == *"what do you want to set up"* ]] && [[ "$out" == *"set up this machine"* ]] &&
    [[ "$out" == *"backend ollama"* ]]
}

test_setup_host_no_disable_password() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_OS_OVERRIDE=Linux "$SPARK" setup --check </dev/null 2>&1) || true
  rm -rf "$tmp"
  # Host mode (--check) must never claim to disable password SSH.
  [[ "$out" != *"Disabled password SSH login"* ]]
}

test_setup_server_check_parity() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  # Drive the wizard: [2] remote, target, "no key" -> bootstrap. ssh/sshpass are mocked so
  # the install set runs against a fake "remote" that mirrors the local checks.
  out=$(printf '2\nme@10.0.0.5\nn\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_OS_OVERRIDE=Linux FAKE_SSH_NVIDIA=1 \
    "$SPARK" setup --check 2>&1) || true
  rm -rf "$tmp"
  [[ "$out" == *"Phase 2: Remote install"* ]] && [[ "$out" == *"NVIDIA Container Toolkit"* ]]
}

test_setup_unknown_flag_fails() {
  local out status
  set +e
  out=$("$SPARK" setup --bogus </dev/null 2>&1); status=$?
  set -e
  [[ "$status" -ne 0 ]] && [[ "$out" == *"Unknown flag"* ]]
}

test_setup_full_check_runs_workspace_phase() {
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" setup --check --full </dev/null 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"spark setup --full"* ]] &&
    [[ "$out" == *"spark ws setup"* ]]
}

# --- Document OCR in setup, doctor and repair ---

# Run a snippet with spark sourced from a copy that a stub then replaces, so the spark process
# that installs the OCR is logged to calls.log instead of run. OCR_FAIL names a failing subcommand.
ocr_fixture() {
  local tmp="$1" snippet="$2"
  [[ -d "${tmp}/bin" ]] || make_fake_bin "${tmp}/bin"
  cp "$SPARK" "${tmp}/spark"
  HOME="${tmp}/home" PATH="${tmp}/bin:$PATH" OCR_CALLS="${tmp}/calls.log" \
    FAKE_DOCKER_INFO_EXIT="${FAKE_DOCKER_INFO_EXIT:-0}" bash -c '
      source "$1"
      cat > "$1" <<"STUB"
#!/usr/bin/env bash
printf "%s\n" "$*" >> "$OCR_CALLS"
if IFS= read -r line; then printf "stdin: %s\n" "$line" >> "$OCR_CALLS"; fi
[[ "$1" != "${OCR_FAIL:-}" ]]
STUB
      detect_target_platform
      report() { printf "skipped=%d failed=%d\n" "${#SETUP_SKIPPED[@]}" "${#SETUP_FAILED[@]}"; }
      SETUP_SKIPPED=(); SETUP_FAILED=()
      eval "$2"
    ' _ "${tmp}/spark" "$snippet" 2>&1
}

OCR_INSTALL_CALLS=$'pull paddleocr-vl\nrun paddleocr-vl --name ocr'

test_setup_ocr_installs_without_prompts() {
  local tmp out auto_yes status=0
  for auto_yes in 0 1; do
    tmp=$(mktemp -d)
    out=$(printf 'n\nn\n' | ocr_fixture "$tmp" "step_ocr ${auto_yes} 0; report") || status=1
    [[ "$(cat "${tmp}/calls.log")" == "$OCR_INSTALL_CALLS" ]] || status=1
    [[ "$out" == *"ready as vllm/ocr"* && "$out" == *"skipped=0 failed=0"* && "$out" != *"[y/N]"* ]] || status=1
    rm -rf "$tmp"
  done
  [[ "$status" -eq 0 ]]
}

test_setup_ocr_launches_pinned_bundle_and_keeps_main() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp out again args status=0 run='source "$1"; detect_target_platform; SETUP_SKIPPED=(); step_ocr 1 0; printf "skipped=%d\n" "${#SETUP_SKIPPED[@]}"'
  tmp=$(mktemp -d); make_fake_bin "${tmp}/bin"
  make_model "${tmp}/home" PaddlePaddle/PaddleOCR-VL-1.8 "$KV_CONFIG" 7ce6ff8e4aac449e61f6086641912161b09216ae
  printf '%s\n' '{"enabled":true,"port":4000,"providers":{"vllm":{"enabled":true}},"main":{"provider":"vllm","model":"Org/Chat"}}' \
    > "${tmp}/home/.config/spark/gateway.json"
  ocr_e2e() {
    HOME="${tmp}/home" PATH="${tmp}/bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_INFO_EXIT=0 \
      FAKE_MANAGED='spark-vllm-chat\tOrg/Chat\t8000\t60\t50\t5\tchat\n' \
      FAKE_HF_ARGS_FILE="${tmp}/hf.log" FAKE_DOCKER_ARGS_FILE="${tmp}/docker.log" \
      FAKE_DOCKER_STOP_FILE="${tmp}/stop.log" bash -c "$run" _ "$SPARK" 2>&1
  }
  out=$(ocr_e2e) || status=1
  again=$(ocr_e2e) || status=1
  args=$(grep -- '--name spark-vllm-ocr' "${tmp}/docker.log")
  [[ "$out" == *"ready as vllm/ocr"* && "$out" == *"skipped=0"* ]] || status=1
  grep -Fxq 'download PaddlePaddle/PaddleOCR-VL-1.8 --revision 7ce6ff8e4aac449e61f6086641912161b09216ae' "${tmp}/hf.log" || status=1
  [[ "$(grep -c . <<<"$args")" == 1 && "$args" == *"--restart unless-stopped"* &&
    "$args" == *"spark.instance=ocr"* && "$args" == *"spark.api=ocr"* && "$args" != *"--trust-remote-code"* ]] || status=1
  [[ "$again" == *"OCR: ready"* && "$again" != *"launching"* ]] || status=1
  jq -e '.main == {provider:"vllm",model:"Org/Chat"}' "${tmp}/home/.config/spark/gateway.json" >/dev/null || status=1
  ! grep -qs 'spark-vllm-chat' "${tmp}/stop.log" || status=1
  [[ "$status" -eq 0 ]] || printf '%s\n%s\n' "$out" "$again" >&2
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

test_setup_ocr_remote_uses_target_spark() {
  local tmp out status=0
  tmp=$(mktemp -d); mkdir -p "${tmp}/remote/.local/bin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$HOME/calls.log"\n' > "${tmp}/remote/.local/bin/spark"
  chmod +x "${tmp}/remote/.local/bin/spark"
  out=$(FAKE_SSH_HOME="${tmp}/remote" ocr_fixture "$tmp" '
    SETUP_TARGET=remote REMOTE_USER=me REMOTE_HOST=10.0.0.5 TGT_BACKEND=vllm
    step_ocr 1 0; report') || status=1
  [[ "$(cat "${tmp}/remote/calls.log")" == "$OCR_INSTALL_CALLS" && ! -e "${tmp}/calls.log" &&
    "$out" == *"skipped=0 failed=0"* ]] || status=1
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

test_setup_ocr_check_changes_nothing() {
  local tmp out state status=0
  tmp=$(mktemp -d)
  for state in "" stopped unhealthy; do
    out=$(FAKE_OCR_STATE="$state" FAKE_DOCKER_ARGS_FILE="${tmp}/docker.log" FAKE_DOCKER_STOP_FILE="${tmp}/docker.log" \
      ocr_fixture "$tmp" 'step_ocr 1 1; report') || status=1
    [[ "$out" == *"OCR: ${state:-missing}"* && "$out" == *"skipped=1 failed=0"* ]] || status=1
  done
  [[ ! -e "${tmp}/calls.log" && ! -e "${tmp}/docker.log" ]] || status=1
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

test_setup_ocr_acts_on_state() {
  local tmp out state expected status=0
  for state in healthy starting stopped unhealthy crashing; do
    tmp=$(mktemp -d)
    case "$state" in
      healthy|starting) expected="" ;;
      stopped) expected="$OCR_INSTALL_CALLS" ;;
      *) expected="${OCR_INSTALL_CALLS} --force" ;;
    esac
    out=$(FAKE_OCR_STATE="$state" ocr_fixture "$tmp" 'step_ocr 0 0; report') || status=1
    [[ "$(cat "${tmp}/calls.log" 2>/dev/null)" == "$expected" && "$out" == *"skipped=0 failed=0"* ]] || {
      printf '%s: %s\n' "$state" "$out" >&2; status=1; }
    rm -rf "$tmp"
  done
  [[ "$status" -eq 0 ]]
}

test_setup_ocr_skips_without_vllm_or_docker() {
  local tmp ollama no_docker status=0
  tmp=$(mktemp -d)
  ollama=$(ocr_fixture "$tmp" 'TGT_BACKEND=ollama; step_ocr 1 0; report') || status=1
  no_docker=$(FAKE_DOCKER_INFO_EXIT=1 ocr_fixture "$tmp" 'step_ocr 1 0; report') || status=1
  [[ "$ollama" == *"needs vLLM"* && "$ollama" == *"skipped=0 failed=0"* &&
    "$no_docker" == *"Docker is not available"* && "$no_docker" == *"skipped=1 failed=0"* &&
    ! -e "${tmp}/calls.log" ]] || status=1
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

test_setup_ocr_failure_still_reaches_workspace() {
  local tmp out step status=0
  for step in pull run; do
    tmp=$(mktemp -d)
    out=$(OCR_FAIL="$step" ocr_fixture "$tmp" '
      run_setup_wizard() { step_ocr "$1" "$2"; }
      cmd_setup_full_workspace() { echo "workspace reached"; }
      cmd_setup --yes --full; echo "rc=$?"') || status=1
    [[ "$out" == *"could not be installed"* && "$out" == *"Skipped steps"*"OCR model"* &&
      "$out" == *"workspace reached"* && "$out" == *"rc=0"* && "$out" != *"Setup incomplete"* ]] || status=1
    [[ "$step" != pull || "$(cat "${tmp}/calls.log")" == "pull paddleocr-vl" ]] || status=1
    rm -rf "$tmp"
  done
  [[ "$status" -eq 0 ]]
}

test_setup_ocr_runs_last_on_every_target() {
  local tmp out status=0 stubs='
    for step in $(compgen -A function step_); do eval "$step() { echo $step; }"; done
    ctx_has() { [[ "$TGT_OS" == Linux ]]; }'
  tmp=$(mktemp -d)
  out=$(ocr_fixture "$tmp" "$stubs; TGT_OS=Linux; run_install_set 1 0") || status=1
  [[ "$out" == *"step_gateway"*"step_control_plane_protect"$'\n'"step_ocr" ]] || status=1
  out=$(ocr_fixture "$tmp" "$stubs; TGT_OS=Darwin TGT_BACKEND=ollama; run_install_set 1 0") || status=1
  [[ "$out" == *"step_gateway"$'\n'"step_ocr" ]] || status=1
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

test_doctor_reports_ocr_state() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp json state expected status=0
  tmp=$(mktemp -d); make_fake_bin "${tmp}/bin"
  for state in healthy starting stopped unhealthy ""; do
    case "$state" in healthy|starting) expected=ok ;; *) expected=fail ;; esac
    json=$(HOME="${tmp}/home" PATH="${tmp}/bin:$PATH" FAKE_DOCKER_INFO_EXIT=0 FAKE_OCR_STATE="$state" \
      "$SPARK" doctor --json 2>/dev/null || true)
    jq -e --arg state "$expected" '.checks[] | select(.label == "OCR model") | .state == $state and
      (.detail | contains("vllm/ocr")) and (if $state == "ok" then (.detail | contains("8801")) else .action == "spark repair" end)' \
      <<<"$json" >/dev/null || { printf '%s: %s\n' "$state" "$json" >&2; status=1; }
  done
  json=$(HOME="${tmp}/home" PATH="${tmp}/bin:$PATH" "$SPARK" doctor --json 2>/dev/null || true)
  jq -e '.checks[] | select(.label == "OCR model") | .state == "skipped"' <<<"$json" >/dev/null || status=1
  json=$(HOME="${tmp}/home" PATH="${tmp}/bin:$PATH" SPARK_BACKEND=ollama SPARK_ACCEL=metal \
    FAKE_DOCKER_INFO_EXIT=0 "$SPARK" doctor --json 2>/dev/null || true)
  jq -e '[.checks[] | select(.label == "OCR model")] == []' <<<"$json" >/dev/null || status=1
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

test_logs_default_ignores_ocr() {
  local tmp out
  tmp=$(mktemp -d); make_fake_bin "${tmp}/bin"
  out=$(HOME="${tmp}/home" PATH="${tmp}/bin:$PATH" FAKE_NAMES='spark-vllm-ocr\nspark-vllm-chat\n' \
    FAKE_MANAGED='spark-vllm-ocr\tPaddlePaddle/PaddleOCR-VL-1.8\t8801\t5\t2\t3\tocr\nspark-vllm-chat\tOrg/Chat\t8000\t60\t50\t5\tchat\n' \
    FAKE_DOCKER_LOGS_FILE="${tmp}/logs.log" "$SPARK" logs 2>&1; cat "${tmp}/logs.log")
  rm -rf "$tmp"
  [[ "$out" == *"logs spark-vllm-chat"* && "$out" != *"Multiple models"* ]]
}

# The chat model is stubbed at its repair boundary; the OCR goes through the real helper.
ocr_repair() {
  local tmp="$1" config="$2" body="$3"
  [[ -d "${tmp}/bin" ]] || make_fake_bin "${tmp}/bin"
  printf '%s\n' "$config" > "${tmp}/home/.config/spark/gateway.json"
  ocr_fixture "$tmp" "
    model_server_repair() { echo \"chat \$3 check=\$1\"; ${CHAT_REPAIR:-:}; }
    model_server_repair_gateway() { echo \"gateway check=\$1\"; }
    rc=0
    ${body} || rc=\$?
    echo \"rc=\$rc\""
}

test_repair_restores_ocr_after_chat_model() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp out main='{"main":{"provider":"vllm","model":"Org/Chat"}}' status=0
  tmp=$(mktemp -d)
  out=$(FAKE_DOCKER_STOP_FILE="${tmp}/stop.log" ocr_repair "$tmp" "$main" 'cmd_repair --yes') || status=1
  [[ "$out" == *"chat Org/Chat check=0"*"OCR: ready"*"rc=0"* &&
    "$(cat "${tmp}/calls.log")" == "$OCR_INSTALL_CALLS" && ! -e "${tmp}/stop.log" ]] || status=1
  jq -e '.main.model == "Org/Chat"' "${tmp}/home/.config/spark/gateway.json" >/dev/null || status=1

  # A chat launch that exits does not stop the OCR, and its status is kept.
  rm -f "${tmp}/calls.log"
  out=$(CHAT_REPAIR='exit 3' ocr_repair "$tmp" "$main" 'cmd_repair --yes') || status=1
  [[ "$out" == *"rc=3"* && "$(cat "${tmp}/calls.log")" == "$OCR_INSTALL_CALLS" ]] || status=1
  out=$(OCR_FAIL=run ocr_repair "$tmp" "$main" 'cmd_repair --yes') || status=1
  [[ "$out" == *"rc=1"* ]] || status=1

  # --check only reports, and the workspace repairs just its chat model.
  rm -f "${tmp}/calls.log"
  out=$(FAKE_OCR_STATE=stopped ocr_repair "$tmp" "$main" 'cmd_repair --check') || status=1
  [[ "$out" == *"chat Org/Chat check=1"*"OCR: stopped"*"rc=1"* ]] || status=1
  out=$(ocr_repair "$tmp" "$main" 'workspace_repair_model_server 0 1 Org/Chat') || status=1
  [[ "$out" == *"chat Org/Chat check=0"*"rc=0"* && "$out" != *"OCR"* && ! -e "${tmp}/calls.log" ]] || status=1
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

test_repair_never_uses_ocr_as_chat_model() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp out ref status=0
  local ocr_row='spark-vllm-ocr\tPaddlePaddle/PaddleOCR-VL-1.8\t8801\t5\t2\t3\tocr\n'
  tmp=$(mktemp -d)
  # Only the OCR runs, as right after setup: no chat model, but the OCR and gateway are repaired.
  out=$(FAKE_MANAGED="$ocr_row" FAKE_OCR_STATE=healthy ocr_repair "$tmp" '{"main":{"provider":"vllm","model":"ocr"}}' 'cmd_repair --yes') || status=1
  [[ "$out" == *"No chat model is selected"*"gateway check=0"*"OCR: ready"*"rc=0"* && "$out" != *"chat "*"check="*"gateway"* ]] || status=1
  # With one chat model next to it, the choice is not ambiguous.
  out=$(FAKE_MANAGED="${ocr_row}"'spark-vllm-chat\tOrg/Chat\t8000\t60\t50\t5\tchat\n' FAKE_OCR_STATE=healthy \
    ocr_repair "$tmp" '{}' 'cmd_repair --yes') || status=1
  [[ "$out" == *"chat Org/Chat check=0"*"rc=0"* ]] || status=1
  for ref in ocr paddleocr-vl PaddlePaddle/PaddleOCR-VL-1.8; do
    out=$(ocr_repair "$tmp" '{}' "(cmd_repair --model ${ref} --yes)") || status=1
    [[ "$out" == *"cannot be the chat model"*"rc=1"* && "$out" != *"check="* ]] || status=1
  done
  [[ ! -e "${tmp}/calls.log" ]] || status=1
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

# --- spark ws ---
make_min_workspace_config() {
  local home="$1" dir
  dir="${home}/.config/spark/workspace"
  mkdir -p "$dir"
  : > "${dir}/docker-compose.yml"
  if [[ ! -f "${dir}/secrets.env" ]]; then
    : > "${dir}/secrets.env"
    chmod 600 "${dir}/secrets.env"
  fi
}

test_help_text_tracks_current_cli() {
  local top bundle dashboard gateway config models repair reinstall uninstall ws recover setup_error status
  top=$("$SPARK" help 2>&1)
  bundle=$("$SPARK" bundle --help 2>&1)
  dashboard=$("$SPARK" dashboard --help 2>&1)
  gateway=$("$SPARK" gateway --help 2>&1)
  config=$("$SPARK" config --help 2>&1)
  models=$("$SPARK" models --help 2>&1)
  repair=$("$SPARK" repair --help 2>&1)
  reinstall=$("$SPARK" reinstall --help 2>&1)
  uninstall=$("$SPARK" uninstall --help 2>&1)
  ws=$("$SPARK" ws --help 2>&1)
  recover=$("$SPARK" ws recover --help 2>&1)
  status=$("$SPARK" status --help 2>&1)
  set +e
  setup_error=$("$SPARK" setup --not-a-real-flag 2>&1)
  set -e

  [[ "$top" == *"Web dashboard, with an optional terminal view"* ]] &&
    [[ "$top" == *"version          Show the installed Spark version"* ]] &&
    [[ "$top" == *"--no-mem-limit"* ]] &&
    [[ "$top" == *"--mtp / --no-mtp"* ]] &&
    [[ "$top" == *"--explain"* ]] &&
    [[ "$top" == *"bundle sync [--check]"* ]] &&
    [[ "$top" == *"spark bundle --help"* ]] &&
    [[ "$top" != *"default: 128K"* ]] &&
    [[ "$top" != *"default: 5"* ]] &&
    [[ "$dashboard" == *"--terminal"* ]] &&
    [[ "$bundle" == *"sync [--check]"* ]] &&
    [[ "$bundle" == *"Run automatically builds its Dockerfile"* ]] &&
    [[ "$dashboard" == *"--watch [seconds]"* ]] &&
    [[ "$gateway" == *"start|stop|status|logs|add|remove"* ]] &&
    [[ "$config" == *"auto-update on|off"* ]] &&
    [[ "$models" == *"recommend [--json]"* ]] &&
    [[ "$top" == *"repair           Repair the model server"* ]] &&
    [[ "$repair" == *"selected model, LiteLLM"* ]] &&
    [[ "$reinstall" == *"--purge-models|--keep-models"* ]] &&
    [[ "$uninstall" == *"-y|--yes"* ]] &&
    [[ "$ws" == *"Reset a Vikunja human or n8n owner password"* ]] &&
    [[ "$ws" == *"SuperSync/Electron"* ]] &&
    [[ "$recover" == *"Vikunja human or n8n owner password"* ]] &&
    [[ "$status" == *"--verbose"* ]] &&
    [[ "$setup_error" == *"--tailscale-mode services|ports"* ]]
}

test_workspace_help_and_command() {
  local out old status
  out=$("$SPARK" ws help 2>&1)
  set +e
  old=$("$SPARK" workspace help 2>&1)
  status=$?
  set -e
  [[ "$out" == *"ws <command>"* ]] && [[ "$out" == *"setup"* ]] &&
    [[ "$out" == *"--tailscale-mode services|ports"* ]] &&
    [[ "$status" -ne 0 ]] &&
    [[ "$old" == *"Unknown command: workspace"* ]]
}

test_workspace_lifecycle_commands() {
  local tmp fake_bin calls out down status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_min_workspace_config "${tmp}/home"
  calls="${tmp}/calls"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" CALLS="$calls" bash -c '
    source "$1"
    workspace_configured() { return 0; }
    workspace_migrate_runtime_config() { printf "migrate\n" >> "$CALLS"; }
    workspace_read_env() { [[ "$1" == HERMES_MODEL ]] && printf "Org/Model\n"; }
    workspace_compose() { printf "compose %s\n" "$*" >> "$CALLS"; }
    cmd_repair() { printf "repair %s\n" "$*" >> "$CALLS"; }
    workspace_tailscale_services_configured() { return 0; }
    workspace_start_hermes_gateway_proxy() { printf "bridge start\n" >> "$CALLS"; }
    workspace_stop_hermes_gateway_proxy() { printf "bridge stop\n" >> "$CALLS"; }
    workspace_start_hermes_vikunja_proxy() { printf "tasks bridge start\n" >> "$CALLS"; }
    workspace_stop_hermes_vikunja_proxy() { printf "tasks bridge stop\n" >> "$CALLS"; }
    workspace_start_hermes_dashboard_proxy() { printf "dashboard proxy start\n" >> "$CALLS"; }
    workspace_stop_hermes_dashboard_proxy() { printf "dashboard proxy stop\n" >> "$CALLS"; }
    workspace_start_hermes_private_proxy() { printf "hermes start\n" >> "$CALLS"; }
    workspace_hermes_running_container_name() { printf "workspace-hermes\n"; }
    nemohermes() { printf "nemohermes %s\n" "$*" >> "$CALLS"; }
    gateway_stop() { printf "gateway stop\n" >> "$CALLS"; }
    workspace_model_running() { return 0; }
    cmd_stop() { printf "model stop %s\n" "$*" >> "$CALLS"; }
    docker() { printf "docker %s\n" "$*" >> "$CALLS"; }
    workspace_start
    workspace_stop
  ' _ "$SPARK"
  out=$("$SPARK" ws help 2>&1)
  set +e
  down=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws down 2>&1)
  status=$?
  set -e
  calls=$(cat "$calls")
  rm -rf "$tmp"
  [[ "$calls" == *"migrate"* ]] &&
    [[ "$calls" == *"compose up -d --remove-orphans"* ]] &&
    [[ "$calls" == *"repair --model Org/Model --tools --no-mtp --yes"* ]] &&
    [[ "$calls" == *"bridge start"* ]] &&
    [[ "$calls" == *"tasks bridge start"* ]] &&
    [[ "$calls" == *"dashboard proxy start"* ]] &&
    [[ "$calls" == *"hermes start"* ]] &&
    [[ "$calls" == *"nemohermes hermes stop"* ]] &&
    [[ "$calls" == *"gateway stop"* ]] &&
    [[ "$calls" == *"bridge stop"* ]] &&
    [[ "$calls" == *"tasks bridge stop"* ]] &&
    [[ "$calls" == *"dashboard proxy stop"* ]] &&
    [[ "$calls" == *"model stop Org/Model"* ]] &&
    [[ "$calls" == *"compose stop"* ]] &&
    [[ "$out" == *"start"* && "$out" == *"stop"* && "$out" == *"restart"* ]] &&
    [[ "$out" != *"down       Stop"* ]] &&
    [[ "$status" -ne 0 ]] && [[ "$down" == *"Unknown ws command: down"* ]]
}

test_workspace_pauses_hermes_without_docker_update() {
  local out
  out=$(bash -c '
    source "$1"
    docker() { printf "docker %s\n" "$*" >&3; return 1; }
    nemohermes() { printf "nemohermes %s\n" "$*" >&3; }
    exec 3>&1
    workspace_pause_hermes_private_proxy && printf "paused\n"
  ' _ "$SPARK")
  [[ "$out" == $'nemohermes hermes stop\npaused' ]]
}

test_workspace_replaces_only_a_changed_hermes_skill() {
  local tmp out
  tmp=$(mktemp -d); mkdir "${tmp}/todoist"; printf 'new\n' > "${tmp}/todoist/SKILL.md"
  out=$(bash -c '
    source "$1"
    nemohermes() {
      case "$*" in
        *" cat "*) [[ -z "$installed" ]] || printf "%s\n" "$installed"; [[ -n "$installed" ]]; return ;;
        *"skill remove"*) [[ -n "$installed" ]] || return 1; installed="" ;;
        *"skill install"*) [[ -z "$installed" ]] || return 1; installed=new ;;
      esac
      printf "%s " "$4" >&3
    }
    exec 3>&1
    for installed in new old ""; do
      nemohermes_skill="$installed"
      workspace_install_hermes_skill "$2" || printf "failed "
      printf "(%s->%s) " "$nemohermes_skill" "$installed"
    done
  ' _ "$SPARK" "${tmp}/todoist")
  rm -rf "$tmp"
  [[ "$out" == "(new->new) todoist ${tmp}/todoist (old->new) ${tmp}/todoist (->new) " ]] || { printf '%s\n' "$out"; return 1; }
}

test_workspace_restart_orders_stop_then_start() {
  local out
  out=$(bash -c '
    source "$1"
    workspace_capture_restart_model() { :; }
    workspace_stop() { printf "stop\n"; }
    workspace_start() { printf "start\n"; }
    workspace_restart
  ' _ "$SPARK")
  [[ "$out" == $'stop\nstart' ]]
}

test_workspace_restart_captures_launch_before_stop_and_discards_it() {
  local out
  out=$(bash -c '
    source "$1"
    BACKEND=vllm
    workspace_read_env() { [[ "$1" == HERMES_MODEL ]] && printf "Org/Model\n"; }
    container_for_ref() { printf "spark-vllm-model\n"; }
    alias_capture_definition() { printf "captured-launch\n"; }
    workspace_stop() { printf "stop:%s\n" "$SPARK_WORKSPACE_RESTART_VLLM_DEFINITION"; }
    workspace_start() { printf "start:%s\n" "$SPARK_WORKSPACE_RESTART_VLLM_DEFINITION"; }
    workspace_restart
    printf "after:%s\n" "$SPARK_WORKSPACE_RESTART_VLLM_DEFINITION"
  ' _ "$SPARK")
  [[ "$out" == *"stop:captured-launch"* ]] &&
    [[ "$out" == *"start:captured-launch"* ]] &&
    [[ "$out" == *"after:"* ]] &&
    [[ "$out" != *"after:captured-launch"* ]]
}

test_workspace_migrates_hermes_model_env_to_main() {
  local tmp fake_bin env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark/workspace"
  printf '%s\n' \
    'HERMES_MODEL=Org/Alpha' \
    'HERMES_LITELLM_MODEL=main' \
    > "${tmp}/home/.config/spark/workspace/secrets.env"
  printf '%s\n' \
    '{"enabled":true,"port":4000,"main":{"provider":"vllm","model":"Org/Alpha"}}' \
    > "${tmp}/home/.config/spark/gateway.json"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm bash -c '
    source "$1"
    workspace_migrate_runtime_config
  ' _ "$SPARK"
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env")
  rm -rf "$tmp"
  [[ "$env" == *$'HERMES_MODEL=main\n'* || "$env" == *$'HERMES_MODEL=main' ]] &&
    [[ "$env" != *"HERMES_LITELLM_MODEL="* ]]
}

test_captured_vllm_launch_defaults_omitted_kv_to_auto() {
  local out definition
  definition='{"kind":"captured-vllm","backend":"vllm","model":"Org/Model","image":"eugr/spark-vllm:latest","image_id":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","vllm_entrypoint":true,"env":{},"vllm_args":["vllm","serve","Org/Model","--port","8000"]}'
  out=$(bash -c '
    source "$1"
    run_backend_vllm() { printf "kv=%s force=%s\nargs=%s\n" "$kv_dtype" "$force" "$ALIAS_VLLM_ARGS_JSON"; }
    run_captured_vllm_definition "$2" "workspace restart" --force
  ' _ "$SPARK" "$definition")
  [[ "$out" == *"kv=auto force=1"* ]] && [[ "$out" == *'"--port","8000"'* ]]
}

test_repair_uses_workspace_restart_snapshot() {
  local out definition
  definition='captured-launch'
  out=$(bash -c '
    source "$1"
    SPARK_WORKSPACE_RESTART_VLLM_DEFINITION_MODEL=Org/Model
    SPARK_WORKSPACE_RESTART_VLLM_DEFINITION="$2"
    model_server_state() { printf "stopped\n"; }
    model_server_ensure_gateway_config() { :; }
    run_captured_vllm_definition() { printf "captured:%s\n" "$*"; }
    cmd_run() { printf "generic:%s\n" "$*"; }
    gateway_set_main_model() { :; }
    gateway_rendered_config_ready() { return 0; }
    docker() { [[ "$*" == *"ps --format"* ]] && printf "%s\n" "$GATEWAY_CONTAINER"; }
    model_server_repair 0 1 Org/Model 1 65536 1
  ' _ "$SPARK" "$definition")
  [[ "$out" == *"captured:captured-launch workspace restart --force"* ]] &&
    [[ "$out" != *"generic:"* ]]
}

test_workspace_repair_is_operator_triggered_only() {
  ! grep -Eq 'enable-linger|spark-workspace[.]service|ws repair --yes --boot' "$SPARK"
}

test_workspace_detects_hermes_mcp_config_drift() {
  bash -c '
    source "$1"
    workspace_hermes_container_name() { printf "openshell-hermes-test\n"; }
    docker() {
      local i
      [[ "$1" == logs ]] || return 1
      printf "[SECURITY] HERMES_MCP_CONFIG_DRIFT: rebuild required\n"
      for ((i = 0; i < 4000; i++)); do
        printf "later container output that must not hide the drift marker\n"
      done
    }
    workspace_hermes_mcp_config_drift_detected
    ! workspace_hermes_mcp_config_consistent
  ' _ "$SPARK"
}

test_workspace_repair_rebuilds_mcp_drift_and_reconciles() {
  local tmp log calls status
  tmp=$(mktemp -d)
  log="${tmp}/calls"
  HOME="${tmp}/home" SPARK_TEST_LOG="$log" bash -c '
    source "$1"
    workspace_require_config() { :; }
    workspace_migrate_runtime_config() { printf "migrate\n" >> "$SPARK_TEST_LOG"; }
    workspace_read_env() { [[ "$1" == HERMES_MODEL ]] && printf "Org/Alpha\n"; }
    workspace_compose() { printf "compose:%s\n" "$*" >> "$SPARK_TEST_LOG"; }
    cmd_repair() { printf "base-repair:%s\n" "$*" >> "$SPARK_TEST_LOG"; }
    workspace_start_hermes_gateway_proxy() { printf "inference-proxy\n" >> "$SPARK_TEST_LOG"; }
    workspace_hermes_mcp_config_drift_detected() { return 0; }
    nemohermes_rebuild_with_workspace_env() { printf "rebuild:%s\n" "$*" >> "$SPARK_TEST_LOG"; }
    workspace_start() { printf "start\n" >> "$SPARK_TEST_LOG"; }
    workspace_configure_hermes_runtime() { printf "runtime\n" >> "$SPARK_TEST_LOG"; }
    workspace_task_manager() { printf "todoist\n"; }
    workspace_setup_hermes_todoist_access() { printf "todoist\n" >> "$SPARK_TEST_LOG"; }
    cmd_workspace_doctor() { printf "doctor:%s\n" "$*" >> "$SPARK_TEST_LOG"; }
    workspace_repair --yes
  ' _ "$SPARK" >/dev/null 2>&1
  status=$?
  calls=$(cat "$log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$calls" == *"base-repair:--model Org/Alpha --tools --no-mtp --yes"* ]] &&
    [[ "$calls" == *"rebuild:--yes"* ]] &&
    [[ "$calls" == *$'rebuild:--yes\nstart\nruntime\ntodoist\ndoctor:--verbose'* ]]
}

test_workspace_repair_force_rebuild_is_explicit() {
  local tmp log calls
  tmp=$(mktemp -d); log="${tmp}/calls"
  HOME="${tmp}/home" SPARK_TEST_LOG="$log" bash -c '
    source "$1"
    workspace_require_config() { :; }
    workspace_migrate_runtime_config() { :; }
    workspace_read_env() { [[ "$1" == HERMES_MODEL ]] && printf "Org/Alpha\n"; }
    workspace_compose() { :; }
    cmd_repair() { :; }
    workspace_start_hermes_gateway_proxy() { :; }
    workspace_hermes_mcp_config_drift_detected() { return 1; }
    nemohermes_rebuild_with_workspace_env() { printf "%s\n" "$*" >> "$SPARK_TEST_LOG"; }
    workspace_start() { :; }
    workspace_configure_hermes_runtime() { :; }
    workspace_task_manager() { printf "todoist\n"; }
    workspace_setup_hermes_todoist_access() { :; }
    cmd_workspace_doctor() { :; }
    workspace_repair --force-hermes-rebuild
  ' _ "$SPARK" >/dev/null 2>&1
  calls=$(cat "$log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$calls" == "--yes --force" ]]
}

test_workspace_hermes_start_uses_official_lifecycle() {
  local out
  out=$(bash -c '
    source "$1"
    private_probes=0
    nemo_calls=""
    workspace_hermes_private_url_ready() {
      private_probes=$((private_probes + 1))
      [[ "$private_probes" -gt 1 ]]
    }
    workspace_hermes_local_api_ready() { return 0; }
    workspace_restore_hermes_container_name() { return 0; }
    nemohermes() { nemo_calls="${nemo_calls}${*}\n"; }
    openshell() { :; }
    workspace_start_hermes_private_proxy
    printf "%b" "$nemo_calls"
  ' _ "$SPARK")
  [[ "$out" == *"hermes start"* ]] && [[ "$out" == *"hermes recover"* ]]
}

test_workspace_hermes_start_recovers_stopped_agent_gateway() {
  local tmp log calls status
  tmp=$(mktemp -d)
  log="${tmp}/calls"
  SPARK_TEST_LOG="$log" bash -c '
    source "$1"
    agent_started=0
    nemohermes() {
      printf "nemohermes:%s\n" "$*" >> "$SPARK_TEST_LOG"
      case "$*" in
        "hermes status")
          [[ "$agent_started" == 1 ]] && printf "Hermes Agent: running\n"
          ;;
        "hermes connect --probe-only") return 1 ;;
        "hermes exec -- sh -lc "*) agent_started=1 ;;
      esac
    }
    sleep() { :; }
    workspace_ensure_hermes_agent_gateway
  ' _ "$SPARK" >/dev/null 2>&1
  status=$?
  calls=$(cat "$log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$calls" == *"nemohermes:hermes connect --probe-only"* ]] &&
    [[ "$calls" == *"nemohermes:hermes exec -- sh -lc nohup hermes gateway run"* ]]
}

test_workspace_bridge_waits_for_delayed_readiness() {
  local tmp out
  tmp=$(mktemp -d)
  out=$(HOME="${tmp}/home" bash -c '
    source "$1"
    probes=0
    gateway_curl() { curl "$@"; }
    workspace_openshell_bridge_ip() { printf "172.19.0.1\n"; }
    docker() {
      case "${1:-}" in
        inspect) printf "true\n" ;;
      esac
    }
    curl() {
      probes=$((probes + 1))
      [[ "$probes" -ge 8 ]]
    }
    sleep() { :; }
    workspace_start_hermes_gateway_proxy
    printf "probes=%s\n" "$probes"
  ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$out" == "probes=8" ]]
}

test_workspace_dashboard_proxy_rewrites_host_on_loopback() {
  local tmp fake_bin docker_args proxy_script
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_DOCKER_ARGS_FILE="${tmp}/docker.log" bash -c '
    source "$1"
    workspace_start_hermes_dashboard_proxy
  ' _ "$SPARK"
  docker_args=$(cat "${tmp}/docker.log")
  proxy_script="${tmp}/home/.config/spark/workspace/hermes-dashboard-proxy.py"
  [[ "$docker_args" == *"--network host"* ]] &&
    [[ "$docker_args" == *"hermes-dashboard-proxy.py 18790 18789"* ]] &&
    grep -Fq 'asyncio.start_server(handle, "127.0.0.1"' "$proxy_script" &&
    grep -Fq 'Host: 127.0.0.1:' "$proxy_script" &&
    grep -Fq 'elif lower.startswith(b"origin:") and websocket:' "$proxy_script"
  local status=$?
  rm -rf "$tmp"
  return "$status"
}

test_workspace_listener_check_allows_only_openshell_gateway_bridge() {
  bash -c '
    source "$1"
    workspace_read_env() { [[ "$1" == WORKSPACE_TAILSCALE_MODE ]] && printf "services\n"; }
    workspace_openshell_bridge_ip() { printf "172.19.0.1\n"; }
    ss() { printf "LISTEN 0 4096 172.19.0.1:4000 0.0.0.0:*\nLISTEN 0 4096 172.19.0.1:3456 0.0.0.0:*\n"; }
    workspace_host_listeners_loopback_only
  ' _ "$SPARK"
}

test_repair_starts_model_with_requested_policy() {
  local tmp out
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/home/.config/spark"
  printf '{}\n' > "${tmp}/home/.config/spark/gateway.json"
  out=$(HOME="${tmp}/home" bash -c '
    source "$1"
    docker() { [[ "$*" == *"ps --format"* ]] && printf "%s\n" "$GATEWAY_CONTAINER"; }
    model_server_state() { printf "stopped\n"; }
    model_server_ensure_gateway_config() { :; }
    gateway_set_main_model() { :; }
    gateway_rendered_config_ready() { return 0; }
    cmd_run() { printf "%s\n" "$*"; }
    ocr_ensure() { :; }
    cmd_repair --model Org/Model --yes --tools --max-len 65536 --no-mtp
  ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$out" == *"Org/Model --no-mtp --tools --max-len 65536 --name model"* ]] && [[ "$out" != *"--no-wait"* ]]
}

test_repair_defaults_to_litellm_main_model() {
  local tmp out
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/home/.config/spark"
  printf '%s\n' '{"main":{"provider":"vllm","model":"Org/Main"}}' > "${tmp}/home/.config/spark/gateway.json"
  out=$(HOME="${tmp}/home" bash -c '
    source "$1"
    model_server_repair() { printf "%s\n" "$*"; }
    ocr_ensure() { :; }
    cmd_repair --yes
  ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$out" == *"0 1 Org/Main 0  0"* ]]
}

test_repair_restarts_model_without_tool_calling() {
  local tmp out
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/home/.config/spark"
  printf '{}\n' > "${tmp}/home/.config/spark/gateway.json"
  out=$(HOME="${tmp}/home" bash -c '
    source "$1"
    docker() { [[ "$*" == *"ps --format"* ]] && printf "%s\n" "$GATEWAY_CONTAINER"; }
    model_server_state() { printf "running+routed\n"; }
    model_server_tool_calling_ready() { return 1; }
    model_server_context_ready() { return 0; }
    model_server_ensure_gateway_config() { :; }
    gateway_set_main_model() { :; }
    gateway_rendered_config_ready() { return 0; }
    cmd_run() { printf "%s\n" "$*"; }
    ocr_ensure() { :; }
    cmd_repair --model Org/Model --yes --tools --max-len 65536 --no-mtp
  ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$out" == *"Org/Model --no-mtp --tools --max-len 65536 --force --name model"* ]]
}

test_repair_model_tool_calling_requires_expected_parser() {
  local tmp fake_bin wrong=0 right=0 profile
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark/profiles"
  profile="${tmp}/home/.config/spark/profiles/Org--Model.json"
  printf '%s\n' '{"tool_call_parser":"qwen3_xml","hf":{"raw":{"model_type":"qwen3_5"}}}' > "$profile"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_MANAGED=$'spark-vllm-model\tOrg/Model\t8000\t1\t1\t0\n' \
    FAKE_DOCKER_CMD_JSON='["Org/Model","--enable-auto-tool-choice","--tool-call-parser","qwen3_xml"]' \
    bash -c 'source "$1"; model_server_tool_calling_ready Org/Model' _ "$SPARK" || wrong=$?
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_MANAGED=$'spark-vllm-model\tOrg/Model\t8000\t1\t1\t0\n' \
    FAKE_DOCKER_CMD_JSON='["Org/Model","--enable-auto-tool-choice","--tool-call-parser","qwen3_coder"]' \
    bash -c 'source "$1"; model_server_tool_calling_ready Org/Model' _ "$SPARK" || right=$?
  rm -rf "$tmp"
  [[ "$wrong" -ne 0 && "$right" -eq 0 ]]
}

test_workspace_hermes_runtime_uses_supported_config_writes() {
  local tmp fake_bin calls wrong=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_HERMES_CONFIG_JSON='{}' \
    bash -c 'source "$1"; workspace_configure_hermes_runtime; workspace_hermes_cli_toolsets_ready' _ "$SPARK"
  calls=$(cat "${tmp}/nemohermes.log")
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama \
    FAKE_HERMES_TOOLS_LIST=$'Built-in toolsets (cli):\n  enabled  terminal\n  enabled  browser' \
    bash -c 'source "$1"; workspace_hermes_cli_toolsets_ready' _ "$SPARK" || wrong=$?
  rm -rf "$tmp"
  [[ "$calls" == *"hermes config set --config-accept-new-path --key model.max_tokens --value 512"* ]] &&
    [[ "$calls" == *"hermes config set --config-accept-new-path --key model.context_length --value 65536"* ]] &&
    [[ "$calls" == *"hermes config set --config-accept-new-path --key agent.reasoning_effort --value none"* ]] &&
    [[ "$calls" == *"hermes config get --format json"* ]] &&
    [[ "$calls" == *"hermes config set --config-accept-new-path --key platform_toolsets.cli --value"* ]] &&
    [[ "$calls" != *"hermes exec --no-tty --timeout 30 -- hermes config set"* ]] &&
    [[ "$calls" != *"hermes tools enable"* ]] &&
    [[ "$calls" != *"hermes tools disable"* ]] &&
    [[ "$wrong" -ne 0 ]]
}

test_workspace_hermes_runtime_saves_the_model_context() {
  local tmp out
  tmp=$(mktemp -d)
  out=$(HOME="$tmp" SPARK_BACKEND=vllm bash -c '
    source "$1"
    nemohermes() { :; }
    workspace_configure_hermes_cli_toolsets() { :; }
    workspace_main_model() { printf "m\n"; }
    workspace_model_context_limit() { printf "131072\n"; }
    workspace_set_env_key HERMES_MODEL main
    workspace_set_env_key HERMES_CONTEXT_MODE max
    workspace_set_env_key HERMES_CONTEXT_LENGTH 262144
    workspace_set_env_key HERMES_MAX_TOKENS 512
    workspace_set_env_key HERMES_REASONING_EFFORT none
    workspace_configure_hermes_runtime || printf "failed "
    workspace_read_env HERMES_CONTEXT_LENGTH
    workspace_hermes_runtime_config_ready && printf "ready\n"
  ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$out" == $'131072\nready' ]] || { printf '%s\n' "$out"; return 1; }
}

test_workspace_keeps_images_changed_in_compose() {
  local tmp out image="docker.n8n.io/n8nio/n8n"
  tmp=$(mktemp -d)
  out=$(HOME="$tmp" bash -c '
    source "$1"
    workspace_task_manager() { printf "todoist\n"; }
    record() { printf "%s %s\n" "$(workspace_read_env WORKSPACE_POSTGRES_IMAGE)" "$(workspace_read_env WORKSPACE_N8N_IMAGE)"; }
    workspace_set_env_key HERMES_MODEL main
    workspace_set_env_key WORKSPACE_POSTGRES_IMAGE postgres:17
    workspace_set_env_key WORKSPACE_N8N_IMAGE "$2:2.30.8"
    workspace_sync_compose_images; record
    printf "services:\n  postgres:\n    image: postgres:17\n  n8n:\n    image: \"%s\"\n" "$2:3.6.8" > "$WORKSPACE_COMPOSE_FILE"
    SPARK_WORKSPACE_READ_ONLY=1 workspace_sync_compose_images >/dev/null; record
    workspace_sync_compose_images; record
    workspace_sync_compose_images
    workspace_compose_images_configured && printf "ready\n"
    workspace_set_env_key WORKSPACE_N8N_IMAGE "$2:2.30.8"
    workspace_write_files_todoist() { record; }
    workspace_write_files >/dev/null; record
    printf "services:\n  n8n:\n    image: \${N8N_IMAGE}\n" > "$WORKSPACE_COMPOSE_FILE"
    workspace_sync_compose_images; record
  ' _ "$SPARK" "$image")
  rm -rf "$tmp"
  [[ "$(printf '%s\n' "$out" | grep -c "^postgres:17 ${image}:2.30.8$")" == 2 ]] &&
    [[ "$(printf '%s\n' "$out" | grep -c "^postgres:17 ${image}:3.6.8$")" == 3 ]] &&
    [[ "$(printf '%s\n' "$out" | grep -c 'Saved the n8n image')" == 1 ]] &&
    [[ "$out" != *"Saved the postgres image"* && "$out" == *$'\nready\n'* ]] || { printf '%s\n' "$out"; return 1; }
}

test_workspace_status_uses_tailscale_services_config() {
  local tmp fake_bin out calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_min_workspace_config "${tmp}/home"
  printf 'WORKSPACE_TAILSCALE_MODE=services\n' > "${tmp}/home/.config/spark/workspace/secrets.env"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_TAILSCALE_FILE="${tmp}/tailscale.log" \
    bash -c 'source "$1"; workspace_print_tailscale_runtime_status' _ "$SPARK" 2>&1)
  calls=$(cat "${tmp}/tailscale.log")
  rm -rf "$tmp"
  [[ "$calls" == *"serve get-config --all"* ]] &&
    [[ "$calls" != *"serve status"* ]] &&
    [[ "$out" == *"Tailscale Services configured"* ]]
}

test_workspace_restores_openshell_hermes_name() {
  local out
  out=$(bash -c '
    source "$1"
    renamed=""
    workspace_hermes_container_name() { printf "workspace-hermes\n"; }
    docker() {
      case "$*" in
        *sandbox-name*) printf "hermes\n" ;;
        *sandbox-id*) printf "abc-123\n" ;;
        "ps -a --format "*) return 0 ;;
        "rename workspace-hermes openshell-hermes-abc-123") renamed="$*" ;;
      esac
    }
    workspace_restore_hermes_container_name
    printf "%s\n" "$renamed"
  ' _ "$SPARK")
  [[ "$out" == "rename workspace-hermes openshell-hermes-abc-123" ]]
}

test_workspace_setup_rejects_bad_tailscale_mode() {
  local out status
  set +e
  out=$("$SPARK" ws setup --task-manager vikunja --tailscale-mode public </dev/null 2>&1); status=$?
  set -e
  [[ "$status" -ne 0 ]] && [[ "$out" == *"--tailscale-mode must be 'services' or 'ports'"* ]]
}

test_workspace_setup_rejects_bad_image_ref() {
  local tmp out status mutated=0
  tmp=$(mktemp -d)
  set +e
  out=$(HOME="${tmp}/home" "$SPARK" ws setup --task-manager vikunja --check --model Org/Alpha \
    --postgres-image 'postgres:18 # broken' </dev/null 2>&1)
  status=$?
  set -e
  [[ -e "${tmp}/home/.config/spark/workspace/secrets.env" ]] && mutated=1
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Invalid Postgres image"* ]] &&
    [[ "$mutated" -eq 0 ]]
}

test_workspace_setup_rejects_multiline_secret() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status mutated=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=$'massimo\nbad' SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  [[ -e "${tmp}/home/.config/spark/workspace/secrets.env" ]] && mutated=1
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Ignoring invalid Workspace username"* ]] &&
    [[ "$out" == *"Workspace username is required"* ]] &&
    [[ "$mutated" -eq 0 ]]
}

make_cached_model() {
  local home="$1" model="$2" dir
  dir="${home}/.cache/huggingface/hub/models--${model//\//--}/snapshots/1"
  mkdir -p "$dir"
  : > "${dir}/config.json"
}

test_workspace_check_no_mutation() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 "$SPARK" ws setup --task-manager vikunja --check --model Org/Alpha 2>&1)
  status=$?
  set -e
  local mutated=0
  [[ -e "${tmp}/home/.config/spark/workspace/docker-compose.yml" ]] && mutated=1
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Workspace incomplete"* ]] &&
    [[ "$mutated" -eq 0 ]]
}

test_workspace_check_existing_config_no_mutation() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file before after
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_TAILSCALE_MODE=services \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  before=$(cat "$env_file")
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\nopenshell-hermes-test\n' \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"CapMap":{"services/tasks":[{"Name":"svc:tasks","Ports":["tcp:443"]}],"services/n8n":[{"Name":"svc:n8n","Ports":["tcp:443"]}],"services/hermes":[{"Name":"svc:hermes","Ports":["tcp:443"]}]}}}' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_VIKUNJA_USER_EXIT=1 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --check --model Org/Alpha 2>&1)
  status=$?
  set -e
  after=$(cat "$env_file")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Workspace incomplete"* ]] &&
    [[ "$before" == "$after" ]] &&
    [[ "$after" == *"VIKUNJA_HERMES_API_STATUS=verified"* ]]
}

test_workspace_check_reports_missing_compose_plugin() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status mutated=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_COMPOSE_VERSION_EXIT=1 FAKE_TAILSCALE_STATUS_EXIT=0 \
    "$SPARK" ws setup --task-manager vikunja --check --model Org/Alpha 2>&1)
  status=$?
  set -e
  [[ -e "${tmp}/home/.config/spark/workspace/docker-compose.yml" ]] && mutated=1
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Docker Compose plugin missing or unusable"* ]] &&
    [[ "$out" == *"Workspace incomplete"* ]] &&
    [[ "$mutated" -eq 0 ]]
}

test_workspace_model_tui_uses_list() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  make_cached_model "${tmp}/home" "Org/Beta"
  out=$(printf '2\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 \
    FAKE_TAILSCALE_STATUS_EXIT=0 "$SPARK" ws setup --task-manager vikunja --check 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Choose the model Hermes will use"* ]] && [[ "$out" == *"Org/Alpha"* ]] && [[ "$out" == *"Org/Beta"* ]]
}

test_workspace_rejects_partial_model() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status dir
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  dir="${tmp}/home/.cache/huggingface/hub/models--Org--Partial"
  mkdir -p "${dir}/snapshots/1" "${dir}/blobs"
  : > "${dir}/snapshots/1/config.json"
  : > "${dir}/blobs/weights.incomplete"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 "$SPARK" ws setup --task-manager vikunja --check --model Org/Partial 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Model not found or not fully downloaded in spark list: Org/Partial"* ]]
}

test_workspace_setup_waits_for_model() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Alpha" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_TOTAL_MEM_GB=121 \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.05-py3" FAKE_NAMES='spark-litellm\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Container '"*"started"* ]] &&
    [[ "$out" == *"started. "*"backend ready"* ]] &&
    [[ "$out" == *"waiting for it to serve"* ]]
}

test_workspace_setup_writes_compose_names() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out compose init tailscale_calls nemo_calls openshell_calls curl_calls docker_calls skill env postgres_env vikunja_env n8n_env workspace_mode compose_mode gateway_mode litellm_mode
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_FILE="${tmp}/tailscale.log" \
    FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_OPENSHELL_FILE="${tmp}/openshell.log" \
    FAKE_OPENSHELL_PROVIDERS_V2=false FAKE_OPENSHELL_PROVIDER_EXISTS=0 \
    FAKE_OPENSHELL_PROVIDER_ATTACHED=0 \
    FAKE_DOCKER_ARGS_FILE="${tmp}/docker.log" \
    FAKE_CURL_FILE="${tmp}/curl.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1 || true)
  compose=$(cat "${tmp}/home/.config/spark/workspace/docker-compose.yml" 2>/dev/null || echo "")
  init=$(cat "${tmp}/home/.config/spark/workspace/init-db.sh" 2>/dev/null || echo "")
  tailscale_calls=$(cat "${tmp}/tailscale.log" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  openshell_calls=$(cat "${tmp}/openshell.log" 2>/dev/null || echo "")
  curl_calls=$(cat "${tmp}/curl.log" 2>/dev/null || echo "")
  docker_calls=$(cat "${tmp}/docker.log" 2>/dev/null || echo "")
  skill=$(cat "${tmp}/home/.config/spark/workspace/hermes-skills/vikunja/SKILL.md" 2>/dev/null || echo "")
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  postgres_env=$(cat "${tmp}/home/.config/spark/workspace/postgres.env" 2>/dev/null || echo "")
  vikunja_env=$(cat "${tmp}/home/.config/spark/workspace/vikunja.env" 2>/dev/null || echo "")
  n8n_env=$(cat "${tmp}/home/.config/spark/workspace/n8n.env" 2>/dev/null || echo "")
  workspace_mode=$(stat -c '%a' "${tmp}/home/.config/spark/workspace" 2>/dev/null || stat -f '%Lp' "${tmp}/home/.config/spark/workspace" 2>/dev/null || echo "")
  compose_mode=$(stat -c '%a' "${tmp}/home/.config/spark/workspace/docker-compose.yml" 2>/dev/null || stat -f '%Lp' "${tmp}/home/.config/spark/workspace/docker-compose.yml" 2>/dev/null || echo "")
  gateway_mode=$(stat -c '%a' "${tmp}/home/.config/spark/gateway.json" 2>/dev/null || stat -f '%Lp' "${tmp}/home/.config/spark/gateway.json" 2>/dev/null || echo "")
  litellm_mode=$(stat -c '%a' "${tmp}/home/.config/spark/litellm_config.yaml" 2>/dev/null || stat -f '%Lp' "${tmp}/home/.config/spark/litellm_config.yaml" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$out" == *"Workspace complete"* ]] &&
    [[ "$(sed -n '1p' <<< "$compose")" == "services:" ]] &&
    [[ "$(sed -n '2p' <<< "$compose")" == "  postgres:" ]] &&
    [[ "$(grep -c '^  \(postgres\|vikunja\|n8n\):$' <<< "$compose")" -eq 3 ]] &&
    [[ "$compose" == *"postgres.env"* ]] && [[ "$compose" == *"vikunja.env"* ]] &&
    [[ "$compose" == *"n8n.env"* ]] && [[ "$compose" != *"secrets.env"* ]] &&
    [[ "$compose" == *"image: postgres:18"* ]] &&
    [[ "$compose" == *"image: vikunja/vikunja:latest"* ]] &&
    [[ "$compose" == *"image: docker.n8n.io/n8nio/n8n:latest"* ]] &&
    [[ "$compose" == *"container_name: workspace-postgres"* ]] &&
    [[ "$compose" == *"container_name: workspace-vikunja"* ]] &&
    [[ "$compose" == *"container_name: workspace-n8n"* ]] &&
    [[ "$compose" != *"vikunja-db"* ]] && [[ "$compose" != *"n8n-db"* ]] &&
    [[ "$compose" != *"spark-vikunja"* ]] && [[ "$init" == *"CREATE DATABASE vikunja"* ]] &&
    [[ "$init" == *"CREATE DATABASE n8n"* ]] && [[ "$init" == *"WHERE NOT EXISTS"* ]] &&
    [[ "$init" == *"ALTER USER vikunja"* ]] && [[ "$init" == *"ALTER USER n8n"* ]] &&
    [[ "$(grep -c 'no-new-privileges:true' <<< "$compose")" -ge 3 ]] &&
    [[ "$(grep -c 'init: true' <<< "$compose")" -ge 3 ]] &&
    [[ "$(grep -c 'stop_grace_period: 30s' <<< "$compose")" -ge 3 ]] &&
    [[ "$(grep -c 'max-size: "10m"' <<< "$compose")" -ge 3 ]] &&
    [[ "$(grep -c 'max-file: "5"' <<< "$compose")" -ge 3 ]] &&
    [[ "$tailscale_calls" == *"serve --bg --service=svc:tasks --https=443 --yes http://127.0.0.1:3456"* ]] &&
    [[ "$nemo_calls" == *"onboard --non-interactive --yes-i-accept-third-party-software --yes --no-gpu --control-ui-port 18789"* ]] &&
    [[ "$nemo_calls" == *"NEMOCLAW_AGENT=hermes"* ]] &&
    [[ "$nemo_calls" == *"NEMOCLAW_PREFERRED_API=openai-completions"* ]] &&
    [[ "$nemo_calls" == *"NEMOCLAW_LOCAL_INFERENCE_TIMEOUT=300"* ]] &&
    [[ "$nemo_calls" == *"NEMOCLAW_SANDBOX_READY_TIMEOUT=600"* ]] &&
    [[ "$nemo_calls" == *"NEMOCLAW_NO_GPU=1"* ]] &&
    [[ "$nemo_calls" == *"NEMOCLAW_SANDBOX_GPU=0"* ]] &&
    [[ "$nemo_calls" == *"TMPDIR=/tmp"* ]] &&
    [[ "$nemo_calls" == *"NEMOCLAW_ENDPOINT_URL=http://host.openshell.internal:4000/v1"* ]] &&
    [[ "$nemo_calls" == *"CHAT_UI_URL=https://hermes.test-tailnet.ts.net"* ]] &&
    [[ "$nemo_calls" == *"hermes skill install "*"/hermes-skills/vikunja"* ]] &&
    [[ "$nemo_calls" == *"hermes config set --config-accept-new-path --key model.max_tokens --value 512"* ]] &&
    [[ "$nemo_calls" == *"hermes config set --config-accept-new-path --key model.context_length --value 65536"* ]] &&
    [[ "$nemo_calls" == *"hermes config set --config-accept-new-path --key agent.reasoning_effort --value none"* ]] &&
    [[ "$nemo_calls" == *"hermes config set --config-accept-new-path --key platform_toolsets.cli --value"* ]] &&
    [[ "$nemo_calls" == *"hermes config set --config-accept-new-path --key web.backend --value ddgs"* ]] &&
    [[ "$nemo_calls" == *"hermes config set --config-accept-new-path --key web.search_backend --value ddgs"* ]] &&
    [[ "$nemo_calls" == *"spark-doctor-delete-probe"* ]] &&
    [[ "$nemo_calls" == *"hermes gateway restart --quiet"* ]] &&
    [[ "$docker_calls" == *"--name spark-hermes-litellm-proxy"* ]] &&
    [[ "$docker_calls" == *"172.19.0.1 4000 127.0.0.1 4000"* ]] &&
    [[ "$docker_calls" == *"--name spark-hermes-vikunja-proxy"* ]] &&
    [[ "$docker_calls" == *"172.19.0.1 3456 127.0.0.1 3456"* ]] &&
    [[ "$openshell_calls" == *"settings set --global --key providers_v2_enabled --value true --yes"* ]] &&
    [[ "$openshell_calls" == *"provider profile import --file "* ]] &&
    [[ "$openshell_calls" == *"provider create --name spark-vikunja --type spark-vikunja-v1 --credential VIKUNJA_API_TOKEN"* ]] &&
    [[ "$openshell_calls" == *"sandbox provider attach hermes spark-vikunja"* ]] &&
    [[ "$openshell_calls" == *"policy update hermes --add-endpoint host.openshell.internal:3456:read-write:rest:enforce --binary /usr/bin/curl --rule-name spark-vikunja-api --wait"* ]] &&
    [[ "$openshell_calls" != *"vk_auto_hermes"* ]] &&
    [[ "$skill" == *"env_vars: [VIKUNJA_API_TOKEN]"* ]] &&
    [[ "$skill" == *"Use Vikunja's REST API directly"* ]] &&
    [[ "$skill" == *"Do not use Electron or an MCP server"* ]] &&
    [[ "$skill" == *"curl -fsS --max-time 10"* ]] &&
    [[ "$curl_calls" == *'"expires_at":"2099-12-31T23:59:59Z"'* ]] &&
    [[ "$curl_calls" == *'"owner_id":3'* ]] &&
    [[ "$curl_calls" == *'/api/v2/tokens'* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=services"* ]] &&
    [[ "$env" == *"VIKUNJA_URL=https://tasks.test-tailnet.ts.net"* ]] &&
    [[ "$env" == *"HERMES_DASHBOARD_PORT=18789"* ]] &&
    [[ "$env" == *"HERMES_MODEL=main"* ]] &&
    [[ "$env" != *"HERMES_LITELLM_MODEL="* ]] &&
    [[ "$env" == *"HERMES_CONTEXT_MODE=custom"* ]] &&
    [[ "$env" == *"HERMES_CONTEXT_LENGTH=65536"* ]] &&
    [[ "$env" == *"HERMES_WEB_PROVIDER=ddgs"* ]] &&
    [[ "$env" == *"HERMES_MAX_TOKENS=512"* ]] &&
    [[ "$env" == *"HERMES_REASONING_EFFORT=none"* ]] &&
    [[ "$env" == *"HERMES_POLICY_TIER=restricted"* ]] &&
    [[ "$env" == *"HERMES_ONBOARD_STATUS=configured"* ]] &&
    [[ "$env" == *"N8N_PROTOCOL=https"* ]] &&
    [[ "$env" == *"N8N_SECURE_COOKIE=true"* ]] &&
    [[ "$n8n_env" == *"N8N_PROTOCOL=https"* ]] &&
    [[ "$n8n_env" == *"N8N_SECURE_COOKIE=true"* ]] &&
    [[ "$env" == *"WORKSPACE_POSTGRES_IMAGE=postgres:18"* ]] &&
    [[ "$env" == *"WORKSPACE_VIKUNJA_IMAGE=vikunja/vikunja:latest"* ]] &&
    [[ "$env" == *"WORKSPACE_N8N_IMAGE=docker.n8n.io/n8nio/n8n:latest"* ]] &&
    [[ "$env" == *"VIKUNJA_HUMAN_USER_STATUS=exists"* ]] &&
    [[ "$env" == *"VIKUNJA_HUMAN_USER_ID=1"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_BOT_USERNAME=bot-hermes"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_BOT_ID=3"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_BOT_STATUS=exists"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_PROJECT_ACCESS_STATUS=verified"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_API_TOKEN=vk_auto_hermes"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_API_STATUS=verified"* ]] &&
    [[ "$env" != *"VIKUNJA_HERMES_PASSWORD="* ]] &&
    [[ "$env" != *"VIKUNJA_HUMAN_PASSWORD=secret123"* ]] &&
    [[ "$postgres_env" == *"VIKUNJA_DATABASE_PASSWORD="* ]] &&
    [[ "$postgres_env" == *"DB_POSTGRESDB_PASSWORD="* ]] &&
    [[ "$postgres_env" != *"N8N_BASIC_AUTH_PASSWORD"* ]] &&
    [[ "$vikunja_env" == *"VIKUNJA_SERVICE_ENABLELINKSHARING=false"* ]] &&
    [[ "$vikunja_env" != *"N8N_BASIC_AUTH_PASSWORD"* ]] &&
    [[ "$n8n_env" == *"NODES_EXCLUDE="*"n8n-nodes-base.executeCommand"* ]] &&
    [[ "$n8n_env" == *"N8N_GIT_NODE_ENABLE_HOOKS=false"* ]] &&
    [[ "$n8n_env" == *"N8N_ENFORCE_SETTINGS_FILE_PERMISSIONS=true"* ]] &&
    [[ "$n8n_env" == *"N8N_COMMUNITY_PACKAGES_ENABLED=false"* ]] &&
    [[ "$n8n_env" == *"N8N_UNVERIFIED_PACKAGES_ENABLED=false"* ]] &&
    [[ "$n8n_env" == *"N8N_VERIFIED_PACKAGES_ENABLED=false"* ]] &&
    [[ "$n8n_env" == *"N8N_COMMUNITY_PACKAGES_MANAGED_BY_ENV=true"* ]] &&
    [[ "$n8n_env" == *"N8N_COMMUNITY_PACKAGES=[]"* ]] &&
    [[ "$n8n_env" != *"VIKUNJA_HUMAN_PASSWORD"* ]] &&
    [[ "$n8n_env" != *"VIKUNJA_DATABASE_PASSWORD"* ]] &&
    [[ "$workspace_mode" == "700" ]] &&
    [[ "$compose_mode" == "644" ]] &&
    [[ "$gateway_mode" == "600" ]] &&
    [[ "$litellm_mode" == "600" ]]
}

test_workspace_model_choice_skips_ocr() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin only_ocr check picker list
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  printf '{"enabled":true}\n' > "${tmp}/home/.config/spark/gateway.json"
  make_cached_model "${tmp}/home" "PaddlePaddle/PaddleOCR-VL-1.8"
  only_ocr=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_TAILSCALE_STATUS_EXIT=0 \
    "$SPARK" ws setup --task-manager vikunja --check 2>&1 </dev/null || true)
  # The OCR sorts before this chat model in the cache.
  make_cached_model "${tmp}/home" "Zeta/Chat"
  check=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_TAILSCALE_STATUS_EXIT=0 \
    "$SPARK" ws setup --task-manager vikunja --check 2>&1 </dev/null || true)
  picker=$(printf '1\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 \
    FAKE_TAILSCALE_STATUS_EXIT=0 "$SPARK" ws setup --task-manager vikunja --check 2>&1 || true)
  list=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" list 2>&1 || true)
  rm -rf "$tmp"
  [[ "$only_ocr" == *"No downloaded models found for Hermes"* ]] &&
    [[ "$check" == *"Model candidate: Zeta/Chat"* ]] &&
    [[ "$picker" == *"[1] Zeta/Chat"* && "$picker" == *"Model is not running: Zeta/Chat"* ]] &&
    [[ "$picker" != *"PaddleOCR-VL"* ]] &&
    [[ "$list" == *"PaddlePaddle/PaddleOCR-VL-1.8"* && "$list" == *"Zeta/Chat"* ]]
}

test_workspace_setup_rejects_ocr_model() {
  local tmp fake_bin ref out status=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "PaddlePaddle/PaddleOCR-VL-1.8"
  for ref in ocr paddleocr-vl PaddlePaddle/PaddleOCR-VL-1.8; do
    out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_TAILSCALE_STATUS_EXIT=0 \
      "$SPARK" ws setup --task-manager vikunja --yes --model "$ref" 2>&1 </dev/null) && status=1
    [[ "$out" == *"Hermes needs a chat model; ${ref} is the OCR model"* ]] || status=1
  done
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    "$SPARK" ws setup --task-manager vikunja --yes --model ocr --remote user@host 2>&1 </dev/null) && status=1
  [[ "$out" == *"ocr is the OCR model"* ]] || status=1
  [[ ! -e "${tmp}/home/.config/spark/workspace" && ! -e "${tmp}/home/.config/spark/gateway.json" ]] || status=1
  rm -rf "$tmp"
  [[ "$status" == 0 ]]
}

test_setup_full_rejects_ocr_model_before_installing() {
  local tmp out rc=0
  tmp=$(mktemp -d); make_fake_bin "$tmp/bin"
  out=$(printf '1\n' | HOME="$tmp/home" PATH="$tmp/bin:$PATH" "$SPARK" setup --full --yes --model ocr 2>&1) || rc=$?
  rm -rf "$tmp"
  [[ "$rc" == 1 && "$out" == *"ocr is the OCR model"* && "$out" != *"what do you want to set up"* ]]
}

test_workspace_setup_registers_dsh_on_first_run() (
  local tmp fake_bin fake_path output
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  fake_bin="$tmp/bin"
  make_fake_bin "$fake_bin"
  make_cached_model "$tmp/home" "Org/Alpha"
  fake_path="$fake_bin:$PATH"
  export HOME="$tmp/home" SPARK_BACKEND=vllm SPARK_OS_OVERRIDE=Linux
  export SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com
  export SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com
  export SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0
  export SPARK_TAILSCALE_SERVICES_TOKEN=fixture-services-token SPARK_DSH_TAILSCALE_USERS=m@example.com
  export FAKE_DSH_SERVICE_LOG="$tmp/dsh.log"
  export FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n'
  output=$(env "PATH=$fake_path" "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha --plugins all </dev/null 2>&1) ||
    { printf '%s\n' "$output"; return 1; }
  [[ "$output" == *"DSH: https://dsh.test-tailnet.ts.net/"* ]] || return 1
  [[ "$(cat "$FAKE_DSH_SERVICE_LOG")" == $'get\ncreate\nadvertise' ]] || return 1
  env "PATH=$fake_path" "$SPARK" ws dsh status | grep -q 'State: ready' || return 1
  export FAKE_NAMES='spark-litellm\n' FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n'
  env "PATH=$fake_path" "$SPARK" ws setup --task-manager vikunja --yes </dev/null >/dev/null 2>&1 || return 1
  [[ "$(cat "$FAKE_DSH_SERVICE_LOG")" == $'get\ncreate\nadvertise' ]]
)

test_workspace_setup_healthy_fast_path_no_mutation() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file compose_file env_before compose_before env_after compose_after compose_calls nemo_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  compose_file="${tmp}/home/.config/spark/workspace/docker-compose.yml"
  env_before=$(cksum "$env_file")
  compose_before=$(cksum "$compose_file")
  : > "${tmp}/compose.log"
  : > "${tmp}/nemohermes.log"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_COMPOSE_FILE="${tmp}/compose.log" FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes 2>&1)
  status=$?
  set -e
  env_after=$(cksum "$env_file")
  compose_after=$(cksum "$compose_file")
  compose_calls=$(cat "${tmp}/compose.log" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$out" == *"Workspace already configured"* ]] &&
    [[ "$env_before" == "$env_after" ]] &&
    [[ "$compose_before" == "$compose_after" ]] &&
    [[ "$compose_calls" != *" up -d"* ]] &&
    [[ "$nemo_calls" != *"onboard"* ]]
}

test_workspace_setup_repairs_compose_drift_without_hermes_onboard() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status compose_file tmp_compose compose compose_calls nemo_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_TAILSCALE_MODE=services \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  compose_file="${tmp}/home/.config/spark/workspace/docker-compose.yml"
  tmp_compose="${compose_file}.tmp"
  grep -v 'init: true' "$compose_file" > "$tmp_compose"
  mv "$tmp_compose" "$compose_file"
  : > "${tmp}/compose.log"
  : > "${tmp}/nemohermes.log"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_COMPOSE_FILE="${tmp}/compose.log" FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes 2>&1)
  status=$?
  set -e
  compose=$(cat "$compose_file" 2>/dev/null || echo "")
  compose_calls=$(cat "${tmp}/compose.log" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$out" == *"Workspace drift detected; reconciling"* ]] &&
    [[ "$(grep -c 'init: true' <<< "$compose")" -ge 3 ]] &&
    [[ "$compose_calls" == *" up -d --remove-orphans"* ]] &&
    [[ "$nemo_calls" != *"onboard"* ]]
}

test_workspace_setup_backs_up_and_normalizes_invalid_env() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file backups env_text
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  printf '%s\n' 'POSTGRES_PASSWORD=duplicate' 'BROKEN LINE' >> "$env_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_BACKUP_SUFFIX=testbackup \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes 2>&1)
  status=$?
  set -e
  backups=$(find "${tmp}/home/.config/spark/workspace" -name 'secrets.env.bak.testbackup' -print 2>/dev/null || true)
  env_text=$(cat "$env_file" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$out" == *"Backed up invalid env file"* ]] &&
    [[ -n "$backups" ]] &&
    [[ "$env_text" != *"BROKEN LINE"* ]] &&
    [[ "$(grep -c '^POSTGRES_PASSWORD=' <<< "$env_text")" -eq 1 ]]
}

test_workspace_setup_refuses_missing_secret_with_data() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file tmp_env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  tmp_env="${env_file}.tmp"
  grep -v '^POSTGRES_PASSWORD=' "$env_file" > "$tmp_env"
  mv "$tmp_env" "$env_file"
  chmod 600 "$env_file"
  mkdir -p "${tmp}/home/.local/share/spark/workspace/postgres"
  printf '%s\n' data > "${tmp}/home/.local/share/spark/workspace/postgres/PG_VERSION"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Missing Postgres password (POSTGRES_PASSWORD) while existing workspace data is present"* ]]
}

test_workspace_setup_fails_when_hermes_onboard_fails() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_NEMOHERMES_EXIT=1 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Hermes onboarding failed"* ]] &&
    [[ "$out" == *"Workspace incomplete"* ]] &&
    [[ "$env" == *"HERMES_ONBOARD_STATUS=manual"* ]]
}

test_workspace_setup_fails_when_session_deletion_is_broken() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_HERMES_SESSION_DELETE_EXIT=1 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Hermes session store does not support deletion"* ]] &&
    [[ "$out" == *"Workspace incomplete"* ]]
}

test_workspace_setup_updates_stale_nemohermes() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin nemo_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.0.55\nLatest maintained version: 0.0.78\nUpdate available:         yes' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$nemo_calls" == *"update --check"* ]] &&
    [[ "$nemo_calls" == *"update --yes"* ]] &&
    [[ "$nemo_calls" == *'NEMOCLAW_CONFIRM_LEGACY_MANAGED_RECREATE=["hermes"]'* ]] &&
    [[ "$nemo_calls" == *"onboard --non-interactive"* ]]
}

test_workspace_setup_stops_when_nemohermes_update_fails() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status nemo_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.0.55\nLatest maintained version: 0.0.78\nUpdate available:         yes' \
    FAKE_NEMOHERMES_UPDATE_EXIT=9 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"NemoHermes update failed"* ]] &&
    [[ "$nemo_calls" == *"update --yes"* ]] &&
    [[ "$nemo_calls" != *"onboard --non-interactive"* ]]
}

test_workspace_setup_accepts_successful_nemohermes_update_postcondition() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin nemo_calls check_count
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_NEMOHERMES_UPDATE_MARKER="${tmp}/nemohermes.updated" \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.0.55\nLatest maintained version: 0.0.78\nUpdate available:         yes' \
    FAKE_NEMOHERMES_UPDATE_AFTER_CHECK=$'Current NemoHermes version: 0.0.78\nLatest maintained version: 0.0.78\nUpdate available:         no' \
    FAKE_NEMOHERMES_UPDATE_EXIT=9 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  check_count=$(grep -c '^update --check$' <<< "$nemo_calls" || true)
  rm -rf "$tmp"
  [[ "$check_count" -ge 2 ]] &&
    [[ "$nemo_calls" == *"update --yes"* ]] &&
    [[ "$nemo_calls" == *"onboard --non-interactive"* ]]
}

test_workspace_setup_keeps_hermes_dashboard_on_loopback() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin docker_calls nemo_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${fake_bin}/sleep"
  chmod +x "${fake_bin}/sleep"
  make_cached_model "${tmp}/home" "Org/Alpha"
  mkdir -p "${tmp}/home/.config/spark/workspace"
  printf 'HERMES_URL=http://127.0.0.1:18789\n' > "${tmp}/home/.config/spark/workspace/secrets.env"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" FAKE_DOCKER_EXEC_FILE="${tmp}/docker-exec.log" \
    FAKE_NAMES=$'openshell-hermes-test\n' FAKE_HERMES_DASHBOARD_EXIT=7 FAKE_TAILSCALE_HERMES_EXIT=7 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  docker_calls=$(cat "${tmp}/docker-exec.log" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$nemo_calls" == *"NEMOCLAW_HERMES_DASHBOARD_HOST=127.0.0.1"* ]] &&
    [[ "$docker_calls" != *"python3 -c"* ]] &&
    [[ "$docker_calls" != *"exec -d -e CHAT_UI_URL=http://127.0.0.1:18789"* ]]
}

test_workspace_tailnet_from_self_dnsname() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"Self":{"DNSName":"sparkbox.test-tailnet.ts.net."}}' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$env" == *"VIKUNJA_URL=https://tasks.test-tailnet.ts.net"* ]] &&
    [[ "$env" == *"N8N_URL=https://n8n.test-tailnet.ts.net"* ]] &&
    [[ "$env" == *"HERMES_URL=https://hermes.test-tailnet.ts.net"* ]]
}

test_workspace_setup_requires_tailnet_urls() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env compose
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"Self":{"TailscaleIPs":["100.64.0.10"]}}' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  compose=$(cat "${tmp}/home/.config/spark/workspace/docker-compose.yml" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Tailscale tailnet DNS suffix not detected"* ]] &&
    [[ "$out" == *"Workspace incomplete"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=manual"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_BIND_ADDR=127.0.0.1"* ]] &&
    [[ "$compose" == *"127.0.0.1:3456:3456"* ]] &&
    [[ "$compose" == *"127.0.0.1:5678:5678"* ]] &&
    [[ "$compose" != *'":3456:3456"'* ]] &&
    [[ "$compose" != *'"0.0.0.0:3456:3456"'* ]] &&
    grep -qx 'VIKUNJA_URL=' <<< "$env" &&
    grep -qx 'N8N_URL=' <<< "$env" &&
    grep -qx 'HERMES_URL=' <<< "$env"
}

test_workspace_ports_requires_magicdns_urls() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env compose
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"Self":{"TailscaleIPs":["100.64.0.10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha --tailscale-mode ports 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  compose=$(cat "${tmp}/home/.config/spark/workspace/docker-compose.yml" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Tailscale MagicDNS/IPv4 not detected for ports fallback"* ]] &&
    [[ "$out" == *"Workspace incomplete"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=manual"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_BIND_ADDR=127.0.0.1"* ]] &&
    [[ "$compose" == *"127.0.0.1:3456:3456"* ]] &&
    [[ "$compose" == *"127.0.0.1:5678:5678"* ]] &&
    [[ "$compose" != *"100.64.0.10:3456:3456"* ]] &&
    grep -qx 'VIKUNJA_URL=' <<< "$env" &&
    grep -qx 'N8N_URL=' <<< "$env" &&
    grep -qx 'HERMES_URL=' <<< "$env"
}

test_workspace_tailscale_ports_fallback() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env compose tailscale_calls nemo_calls out doctor
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_VERSION=1.84.0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10","fd7a:115c:a1e0::10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 FAKE_TAILSCALE_FILE="${tmp}/tailscale.log" \
    FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha --tailscale-mode ports \
      --postgres-image postgres:18.1 --vikunja-image vikunja/vikunja:1.2.3 \
      --n8n-image docker.n8n.io/n8nio/n8n:1.100.0 2>&1 || true)
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  compose=$(cat "${tmp}/home/.config/spark/workspace/docker-compose.yml" 2>/dev/null || echo "")
  tailscale_calls=$(cat "${tmp}/tailscale.log" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  doctor=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_VERSION=1.84.0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10","fd7a:115c:a1e0::10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --verbose --model Org/Alpha 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Tailscale MagicDNS port fallback configured"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=ports"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_BIND_ADDR=100.64.0.10"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_DNS_NAME=sparkbox.test-tailnet.ts.net"* ]] &&
    [[ "$env" == *"VIKUNJA_URL=http://sparkbox.test-tailnet.ts.net:3456"* ]] &&
    [[ "$env" == *"N8N_URL=http://sparkbox.test-tailnet.ts.net:5678"* ]] &&
    [[ "$env" == *"HERMES_URL=http://sparkbox.test-tailnet.ts.net:18789"* ]] &&
    [[ "$nemo_calls" == *"CHAT_UI_URL=http://sparkbox.test-tailnet.ts.net:18789"* ]] &&
    [[ "$nemo_calls" != *"CHAT_UI_URL=https://hermes.test-tailnet.ts.net"* ]] &&
    [[ "$env" == *"N8N_PROTOCOL=http"* ]] &&
    [[ "$env" == *"N8N_SECURE_COOKIE=false"* ]] &&
    [[ "$env" == *"WORKSPACE_POSTGRES_IMAGE=postgres:18.1"* ]] &&
    [[ "$env" == *"WORKSPACE_VIKUNJA_IMAGE=vikunja/vikunja:1.2.3"* ]] &&
    [[ "$env" == *"WORKSPACE_N8N_IMAGE=docker.n8n.io/n8nio/n8n:1.100.0"* ]] &&
    [[ "$compose" == *"image: postgres:18.1"* ]] &&
    [[ "$compose" == *"image: vikunja/vikunja:1.2.3"* ]] &&
    [[ "$compose" == *"image: docker.n8n.io/n8nio/n8n:1.100.0"* ]] &&
    [[ "$compose" == *"100.64.0.10:3456:3456"* ]] &&
    [[ "$compose" == *"100.64.0.10:5678:5678"* ]] &&
    [[ "$tailscale_calls" != *"serve --service=svc:"* ]] &&
    [[ "$doctor" == *"[x] Compose uses private host bindings only"* ]] &&
    [[ "$doctor" == *"[x] Tailscale supports selected private access mode"* ]] &&
    [[ "$doctor" == *"[x] Tailscale mode is Services or ports"* ]] &&
    [[ "$doctor" == *"[x] Tailscale workspace URLs respond"* ]]
}

test_workspace_setup_updates_old_tailscale_for_services() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out env tailscale_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_VERSION=1.84.0 FAKE_TAILSCALE_VERSION_AFTER_UPDATE=1.96.5 \
    FAKE_TAILSCALE_UPDATE_MARKER="${tmp}/tailscale.updated" FAKE_TAILSCALE_FILE="${tmp}/tailscale.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1 || true)
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  tailscale_calls=$(cat "${tmp}/tailscale.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$out" == *"Tailscale is older than 1.86; attempting update"* ]] &&
    [[ "$out" == *"Tailscale updated"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=services"* ]] &&
    [[ "$tailscale_calls" == *"update"* ]] &&
    [[ "$tailscale_calls" == *"serve --bg --service=svc:tasks"* ]]
}

test_workspace_setup_defaults_to_services_from_ports_workspace() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out env tailscale_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10","fd7a:115c:a1e0::10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha --tailscale-mode ports >/dev/null 2>&1 || true
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10","fd7a:115c:a1e0::10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 FAKE_TAILSCALE_FILE="${tmp}/tailscale.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1 || true)
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  tailscale_calls=$(cat "${tmp}/tailscale.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$out" == *"Tailscale Services configured"* || "$out" == *"Workspace drift detected; reconciling"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=services"* ]] &&
    [[ "$env" == *"VIKUNJA_URL=https://tasks.test-tailnet.ts.net"* ]] &&
    [[ "$env" == *"N8N_URL=https://n8n.test-tailnet.ts.net"* ]] &&
    [[ "$env" == *"HERMES_URL=https://hermes.test-tailnet.ts.net"* ]] &&
    [[ "$tailscale_calls" == *"serve --bg --service=svc:tasks --https=443 --yes http://127.0.0.1:3456"* ]] &&
    [[ "$tailscale_calls" == *"serve --bg --service=svc:n8n --https=443 --yes http://127.0.0.1:5678"* ]] &&
    [[ "$tailscale_calls" == *"serve --bg --service=svc:hermes --https=443 --yes http://127.0.0.1:18790"* ]]
}

test_workspace_setup_reports_missing_tailscale_services_hitl() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env tailscale_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"],"CapMap":{"services/tasks":[{"Name":"svc:tasks","Ports":["tcp:443"]}],"services/n8n":[{"Name":"svc:n8n","Ports":["tcp:443"]}]}}}' \
    FAKE_TAILSCALE_FILE="${tmp}/tailscale.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  tailscale_calls=$(cat "${tmp}/tailscale.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Tailscale Services must be created/approved in the Tailscale admin console"* ]] &&
    [[ "$out" == *"Open: https://login.tailscale.com/admin/services"* ]] &&
    [[ "$out" == *"hermes (tcp:443)"* ]] &&
    [[ "$out" == *"Approve/authorize host: sparkbox.test-tailnet.ts.net"* ]] &&
    [[ "$out" == *"Tailscale Services not registered/authorized: hermes:443"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=manual"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_LAST_ERROR=missing-service"* ]] &&
    [[ "$tailscale_calls" != *"serve --bg --service=svc:"* ]]
}

test_workspace_setup_yes_does_not_fallback_when_services_disabled() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env nemo_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10","fd7a:115c:a1e0::10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 FAKE_TAILSCALE_SERVE_EXIT=1 FAKE_TAILSCALE_SERVE_STDERR='Serve is not enabled on your tailnet.\nTo enable, visit:\n\n         https://login.tailscale.com/f/serve?node=test' FAKE_TAILSCALE_GET_CONFIG_EXIT=1 FAKE_TAILSCALE_SERVE_CONFIG='not-configured' FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Tailscale Serve is not enabled for this tailnet"* ]] &&
    [[ "$out" == *"https://login.tailscale.com/f/serve?node=test"* ]] &&
    [[ "$out" == *"Workspace incomplete"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=manual"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_LAST_ERROR=serve-disabled"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_ENABLE_URL=https://login.tailscale.com/f/serve?node=test"* ]] &&
    [[ "$nemo_calls" != *"onboard"* ]]
}

test_workspace_setup_reports_tailscale_service_pending_approval() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env nemo_calls serve_config
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  serve_config='{"version":"0.0.1","services":{"svc:tasks":{"endpoints":{"tcp:443":"http://127.0.0.1:3456"}},"svc:n8n":{"endpoints":{"tcp:443":"http://127.0.0.1:5678"}},"svc:hermes":{"endpoints":{"tcp:443":"http://127.0.0.1:18790"}}}}'
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"],"Tags":["tag:spark"],"CapMap":{"services/tasks":[{"Name":"svc:tasks","Ports":["tcp:443"]}],"services/n8n":[{"Name":"svc:n8n","Ports":["tcp:443"]}],"services/hermes":[{"Name":"svc:hermes","Ports":["tcp:443"]}]}}}' \
    FAKE_TAILSCALE_SERVE_CONFIG="$serve_config" FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Tailscale Services configured locally"* ]] &&
    [[ "$out" == *"Tailscale Service host pending admin approval"* ]] &&
    [[ "$out" == *"Open: https://login.tailscale.com/admin/services"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=services"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_LAST_ERROR=pending-approval"* ]] &&
    [[ "$nemo_calls" != *"onboard"* ]]
}

test_workspace_waits_for_delayed_tailscale_service_approval() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin status status_file updater initial_json approved_json
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark/workspace"
  printf 'WORKSPACE_TAILSCALE_MODE=services\n' > "${tmp}/home/.config/spark/workspace/secrets.env"
  status_file="${tmp}/tailscale-status.json"
  initial_json='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"],"Tags":["tag:spark"],"CapMap":{"services/tasks":[{"Name":"svc:tasks","Ports":["tcp:443"]}],"services/n8n":[{"Name":"svc:n8n","Ports":["tcp:443"]}],"services/hermes":[{"Name":"svc:hermes","Ports":["tcp:443"]}]}}}'
  approved_json='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"],"Tags":["tag:spark"],"CapMap":{"services/tasks":[{"Name":"svc:tasks","Ports":["tcp:443"]}],"services/n8n":[{"Name":"svc:n8n","Ports":["tcp:443"]}],"services/hermes":[{"Name":"svc:hermes","Ports":["tcp:443"]}],"service-host":[{"Name":"svc:tasks"},{"Name":"svc:n8n"},{"Name":"svc:hermes"}]}}}'
  printf '%s\n' "$initial_json" > "$status_file"
  ( sleep 0.2; printf '%s\n' "$approved_json" > "$status_file" ) &
  updater=$!
  set +e
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_TAILSCALE_APPROVAL_WAIT_ATTEMPTS=20 SPARK_WORKSPACE_TAILSCALE_APPROVAL_WAIT_DELAY=0.1 \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_STATUS_JSON_FILE="$status_file" \
    bash -c 'source "$1"; workspace_tailscale_wait_for_service_host_advertised' bash "$SPARK"
  status=$?
  set -e
  wait "$updater" 2>/dev/null || true
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]]
}

test_workspace_setup_reports_missing_tailscale_tag() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env nemo_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"],"CapMap":{"services/tasks":[{"Name":"svc:tasks","Ports":["tcp:443"]}],"services/n8n":[{"Name":"svc:n8n","Ports":["tcp:443"]}],"services/hermes":[{"Name":"svc:hermes","Ports":["tcp:443"]}]}}}' \
    FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Tailscale Services require this machine to use a tag identity"* ]] &&
    [[ "$out" == *"Create tag: tag:spark"* ]] &&
    [[ "$out" == *"Assign tag:spark to machine: sparkbox.test-tailnet.ts.net"* ]] &&
    [[ "$out" == *"Tailscale machine is not tagged for Services"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=manual"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_LAST_ERROR=missing-tag"* ]] &&
    [[ "$nemo_calls" != *"onboard"* ]]
}

test_workspace_setup_reports_missing_tailscale_operator() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env nemo_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_SERVE_EXIT=1 FAKE_TAILSCALE_SERVE_STDERR="Access denied: serve config denied\nUse 'sudo tailscale serve --bg --service=svc:tasks --https=443 --yes http://127.0.0.1:3456'.\nTo not require root, use 'sudo tailscale set --operator=\$USER' once." \
    FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Tailscale Serve needs local operator permission"* ]] &&
    [[ "$out" == *"sudo tailscale set --operator=\$USER"* ]] &&
    [[ "$out" == *"Tailscale operator permission is not configured"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=manual"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_LAST_ERROR=operator-missing"* ]] &&
    [[ "$nemo_calls" != *"onboard"* ]]
}

test_workspace_setup_interactive_offers_ports_fallback_when_services_disabled() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env nemo_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(printf '\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ASSUME_INTERACTIVE=1 \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10","fd7a:115c:a1e0::10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 FAKE_TAILSCALE_SERVE_EXIT=1 FAKE_TAILSCALE_SERVE_STDERR='Serve is not enabled on your tailnet.' FAKE_TAILSCALE_GET_CONFIG_EXIT=1 FAKE_TAILSCALE_SERVE_CONFIG='not-configured' FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_NAMES='spark-litellm\n' FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --model Org/Alpha 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Use temporary Tailscale port URLs instead of Services for now?"* ]] &&
    [[ "$out" != *"using ports fallback"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=manual"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_LAST_ERROR=serve-disabled"* ]] &&
    [[ "$nemo_calls" != *"onboard"* ]]
}

test_workspace_setup_explicit_services_does_not_fall_back_to_ports() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env nemo_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10","fd7a:115c:a1e0::10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 FAKE_TAILSCALE_SERVE_EXIT=1 FAKE_TAILSCALE_SERVE_STDERR='Serve is not enabled on your tailnet.' FAKE_TAILSCALE_GET_CONFIG_EXIT=1 FAKE_TAILSCALE_SERVE_CONFIG='not-configured' FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha --tailscale-mode services 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Tailscale Serve is not enabled for this tailnet"* ]] &&
    [[ "$out" == *"Hermes onboarding skipped until Tailscale private access is configured"* ]] &&
    [[ "$out" != *"using ports fallback"* ]] &&
    [[ "$env" == *"WORKSPACE_TAILSCALE_MODE=manual"* ]] &&
    [[ "$nemo_calls" != *"onboard"* ]]
}

test_workspace_setup_blocks_tailscale_funnel() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status tailscale_calls nemo_calls mutated=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_FUNNEL_EXIT=0 FAKE_TAILSCALE_FUNNEL_STATUS='https://public.example.com (Funnel on)\n' \
    FAKE_TAILSCALE_FILE="${tmp}/tailscale.log" FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  tailscale_calls=$(cat "${tmp}/tailscale.log" 2>/dev/null || echo "")
  nemo_calls=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  [[ -e "${tmp}/home/.config/spark/workspace/secrets.env" || -e "${tmp}/home/.config/spark/workspace/docker-compose.yml" ]] && mutated=1
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Tailscale Funnel is active; rerun with --funnel-action reset"* ]] &&
    [[ "$tailscale_calls" != *"funnel reset"* ]] &&
    [[ "$tailscale_calls" != *"serve --bg --service=svc:"* ]] &&
    [[ "$nemo_calls" != *"onboard"* ]] &&
    [[ "$mutated" -eq 0 ]]
}

test_workspace_setup_resets_tailscale_funnel_with_flag() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status tailscale_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_FUNNEL_EXIT=0 FAKE_TAILSCALE_FUNNEL_STATUS='https://public.example.com (Funnel on)\n' \
    FAKE_TAILSCALE_FUNNEL_RESET_MARKER="${tmp}/funnel.reset" \
    FAKE_TAILSCALE_FILE="${tmp}/tailscale.log" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha --funnel-action reset 2>&1)
  status=$?
  set -e
  tailscale_calls=$(cat "${tmp}/tailscale.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$out" == *"Tailscale Funnel reset"* ]] &&
    [[ "$tailscale_calls" == *"funnel reset"* ]] &&
    [[ "$tailscale_calls" == *"serve --bg --service=svc:"* ]]
}

test_workspace_setup_check_reports_funnel_without_reset() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status tailscale_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_FUNNEL_EXIT=0 \
    FAKE_TAILSCALE_FUNNEL_STATUS='https://public.example.com (Funnel on)\n' \
    FAKE_TAILSCALE_FILE="${tmp}/tailscale.log" FAKE_NAMES='spark-litellm\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --check --model Org/Alpha 2>&1)
  status=$?
  set -e
  tailscale_calls=$(cat "${tmp}/tailscale.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Tailscale Funnel is active; public internet exposure must be removed"* ]] &&
    [[ "$tailscale_calls" != *"funnel reset"* ]]
}

test_workspace_setup_repairs_shared_postgres_runtime() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_COMPOSE_EXEC_FILE="${tmp}/compose-exec.log" \
    FAKE_PG_ROLE_VIKUNJA=0 FAKE_PG_ROLE_N8N=0 FAKE_PG_DB_VIKUNJA=0 FAKE_PG_DB_N8N=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  calls=$(cat "${tmp}/compose-exec.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$calls" == *"CREATE USER vikunja"* ]] &&
    [[ "$calls" == *"CREATE DATABASE vikunja"* ]] &&
    [[ "$calls" == *"CREATE USER n8n"* ]] &&
    [[ "$calls" == *"CREATE DATABASE n8n"* ]]
}

test_workspace_setup_fails_when_vikunja_token_creation_fails() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out env status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_VIKUNJA_TOKEN_CREATE_EXIT=1 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Could not configure Vikunja bot-hermes automatically"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_API_STATUS=manual"* ]] &&
    [[ "$env" != *"VIKUNJA_HERMES_API_TOKEN=vk_auto_hermes"* ]]
}

test_workspace_setup_waits_for_vikunja_cli() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env count
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_WAIT_SLEEP=0 SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo \
    SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com SPARK_WORKSPACE_N8N_PASSWORD=secret456 \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_VIKUNJA_USER_LIST_READY_AFTER=2 \
    FAKE_VIKUNJA_USER_LIST_COUNT_FILE="${tmp}/vikunja-count" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  count=$(cat "${tmp}/vikunja-count" 2>/dev/null || echo 0)
  rm -rf "$tmp"
  [[ "$count" -ge 2 ]] &&
    [[ "$env" == *"VIKUNJA_HUMAN_USER_STATUS=exists"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_BOT_STATUS=exists"* ]] &&
    [[ "$env" != *"VIKUNJA_HUMAN_PASSWORD=secret123"* ]]
}

test_workspace_setup_creates_hermes_bot() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin compose_calls curl_calls env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_COMPOSE_EXEC_FILE="${tmp}/compose-exec.log" \
    FAKE_CURL_FILE="${tmp}/curl.log" FAKE_VIKUNJA_BOTS_JSON='{"items":[]}' \
    FAKE_VIKUNJA_USER_LIST='| 1 | massimo | m@example.com | active |\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  compose_calls=$(cat "${tmp}/compose-exec.log" 2>/dev/null || echo "")
  curl_calls=$(cat "${tmp}/curl.log" 2>/dev/null || echo "")
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$compose_calls" != *"user create -u hermes"* ]] &&
    [[ "$curl_calls" == *"-X POST http://127.0.0.1:3456/api/v2/user/bots"* ]] &&
    [[ "$curl_calls" == *'"username":"bot-hermes"'* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_BOT_STATUS=created"* ]] &&
    [[ "$env" != *"VIKUNJA_HERMES_PASSWORD="* ]]
}

test_workspace_setup_requires_hermes_vikunja_api_access() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 SPARK_WORKSPACE_HERMES_API_ATTEMPTS=1 \
    FAKE_HERMES_VIKUNJA_API_EXIT=1 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Could not give Hermes verified Vikunja API access"* ]]
}

test_workspace_setup_resolves_unicode_vikunja_user_id() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env user_list
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  user_list='┌────┬──────────┬─────────────────┬────────┐\n│ ID │ USERNAME │      EMAIL      │ STATUS │\n├────┼──────────┼─────────────────┼────────┤\n│ 7  │ massimo  │ m@example.com   │ Active │\n└────┴──────────┴─────────────────┴────────┘\n'
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_VIKUNJA_USER_LIST="$user_list" \
    FAKE_VIKUNJA_BOTS_JSON='{"items":[{"id":3,"username":"bot-hermes","name":"Hermes","bot_owner_id":7}]}' \
    FAKE_VIKUNJA_USER_JSON='{"id":3,"username":"bot-hermes","email":"","bot_owner_id":7}' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$env" == *"VIKUNJA_HUMAN_USER_ID=7"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_API_STATUS=verified"* ]]
}

test_workspace_setup_shares_projects_with_hermes_bot() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin curl_calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_CURL_FILE="${tmp}/curl.log" FAKE_VIKUNJA_PROJECT_USERS_JSON='{"items":[]}' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  curl_calls=$(cat "${tmp}/curl.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$curl_calls" == *"-X POST http://127.0.0.1:3456/api/v2/projects/10/users"* ]] &&
    [[ "$curl_calls" == *'"username":"bot-hermes","permission":1'* ]]
}

test_workspace_rejects_regular_user_token_for_hermes() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_VIKUNJA_CREATED_TOKEN=vk_regular \
    FAKE_VIKUNJA_USER_JSON='{"id":2,"username":"hermes","email":"hermes@spark.invalid","bot_owner_id":0}' \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$env" == *"VIKUNJA_HERMES_API_STATUS=wrong-user"* ]] &&
    [[ "$env" != *"VIKUNJA_HERMES_PROJECT_ACCESS_STATUS=verified"* ]]
}

test_workspace_rejects_bot_owned_by_another_user() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_VIKUNJA_CREATED_TOKEN=vk_foreign_bot \
    FAKE_VIKUNJA_USER_JSON='{"id":3,"username":"bot-hermes","email":"","bot_owner_id":9}' \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$env" == *"VIKUNJA_HUMAN_USER_ID=1"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_API_STATUS=wrong-user"* ]]
}

test_workspace_setup_never_persists_human_password_on_vikunja_failure() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_VIKUNJA_USER_LIST='| 9 | someone | s@example.com | active |\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1 || true)
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$out" == *"Vikunja user not verified: massimo"* ]] &&
    [[ "$env" != *"VIKUNJA_HUMAN_PASSWORD="* ]] &&
    [[ "$env" != *"VIKUNJA_HUMAN_RECOVERY_PASSWORD="* ]] &&
    [[ "$env" == *"VIKUNJA_HUMAN_USER_STATUS=manual"* ]]
}

test_workspace_setup_preserves_existing_secrets() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env_file pg_before vdb_before n8n_before token_before token_after pg_after vdb_after n8n_after
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_VIKUNJA_CREATED_TOKEN=vk_keep \
    SPARK_WORKSPACE_VIKUNJA_IMAGE=vikunja/vikunja:1.0.0 \
    SPARK_WORKSPACE_N8N_IMAGE=docker.n8n.io/n8nio/n8n:1.100.0 \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  pg_before=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$env_file")
  vdb_before=$(sed -n 's/^VIKUNJA_DATABASE_PASSWORD=//p' "$env_file")
  n8n_before=$(sed -n 's/^DB_POSTGRESDB_PASSWORD=//p' "$env_file")
  token_before=$(sed -n 's/^VIKUNJA_HERMES_API_TOKEN=//p' "$env_file")
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=changed123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=changed456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  pg_after=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$env_file")
  vdb_after=$(sed -n 's/^VIKUNJA_DATABASE_PASSWORD=//p' "$env_file")
  n8n_after=$(sed -n 's/^DB_POSTGRESDB_PASSWORD=//p' "$env_file")
  token_after=$(sed -n 's/^VIKUNJA_HERMES_API_TOKEN=//p' "$env_file")
  rm -rf "$tmp"
  [[ -n "$pg_before" ]] && [[ "$pg_before" == "$pg_after" ]] &&
    [[ "$vdb_before" == "$vdb_after" ]] &&
    [[ "$n8n_before" == "$n8n_after" ]] &&
    [[ "$token_before" == "vk_keep" ]] && [[ "$token_before" == "$token_after" ]]
}

test_workspace_setup_missing_required_values_do_not_pollute_env() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file env=""
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha </dev/null 2>&1)
  status=$?
  set -e
  [[ -f "$env_file" ]] && env=$(cat "$env_file")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Workspace username is required"* ]] &&
    [[ "$env" != *"✗"* ]] &&
    [[ "$env" != *"is required"* ]]
}

test_workspace_setup_generates_prints_and_forgets_passwords() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out env vikunja_env n8n_env passwords first second
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    FAKE_VIKUNJA_USER_LIST='| 2 | hermes | hermes@spark.invalid | active |\n' \
    FAKE_VIKUNJA_CREATED_USER_FILE="${tmp}/vikunja.user" \
    FAKE_VIKUNJA_BOTS_JSON='{"items":[{"id":3,"username":"bot-hermes","bot_owner_id":9}]}' \
    FAKE_VIKUNJA_USER_JSON='{"id":3,"username":"bot-hermes","email":"","bot_owner_id":9}' \
    FAKE_N8N_LOGIN_EXIT=7 FAKE_N8N_LOGIN_AFTER_OWNER=1 FAKE_N8N_OWNER_MARKER="${tmp}/n8n.owner" \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --no-smtp --model Org/Alpha 2>&1 || true)
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env")
  vikunja_env=$(cat "${tmp}/home/.config/spark/workspace/vikunja.env")
  n8n_env=$(cat "${tmp}/home/.config/spark/workspace/n8n.env")
  passwords=$(sed -n 's/^    password: //p' <<< "$out")
  first=$(sed -n '1p' <<< "$passwords"); second=$(sed -n '2p' <<< "$passwords")
  rm -rf "$tmp"
  [[ "$out" == *"Save these passwords now"* ]] &&
    [[ -n "$first" && -n "$second" && "$first" != "$second" ]] &&
    [[ "$env$vikunja_env$n8n_env" != *"$first"* ]] &&
    [[ "$env$vikunja_env$n8n_env" != *"$second"* ]] &&
    [[ "$env$vikunja_env$n8n_env" != *"VIKUNJA_HUMAN_RECOVERY_PASSWORD="* ]] &&
    [[ "$env$vikunja_env$n8n_env" != *"N8N_BASIC_AUTH_PASSWORD="* ]]
}

test_workspace_setup_accepts_password_flags_and_files() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  printf '%s\n' 'N8nFilePassword456' > "${tmp}/n8n.pass"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    FAKE_VIKUNJA_USER_LIST='| 2 | hermes | hermes@spark.invalid | active |\n' \
    FAKE_VIKUNJA_CREATED_USER_FILE="${tmp}/vikunja.user" \
    FAKE_VIKUNJA_BOTS_JSON='{"items":[{"id":3,"username":"bot-hermes","bot_owner_id":9}]}' \
    FAKE_VIKUNJA_USER_JSON='{"id":3,"username":"bot-hermes","email":"","bot_owner_id":9}' \
    FAKE_N8N_LOGIN_EXIT=7 FAKE_N8N_LOGIN_AFTER_OWNER=1 FAKE_N8N_OWNER_MARKER="${tmp}/n8n.owner" \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --no-smtp --model Org/Alpha \
      --vikunja-password VikunjaFlagPassword123 --n8n-password-file "${tmp}/n8n.pass" 2>&1 || true)
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env")
  rm -rf "$tmp"
  [[ "$out" == *"password: VikunjaFlagPassword123"* ]] &&
    [[ "$out" == *"password: N8nFilePassword456"* ]] &&
    [[ "$out" == *"prefer --vikunja-password-file"* ]] &&
    [[ "$env" != *"VikunjaFlagPassword123"* ]] && [[ "$env" != *"N8nFilePassword456"* ]]
}

test_workspace_setup_prompts_for_existing_vikunja_password() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env_file staged out env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=InitialPassword123 \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com SPARK_WORKSPACE_N8N_PASSWORD=secret456 \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  staged="${env_file}.staged"
  grep -v '^VIKUNJA_HERMES_BOT_STATUS=' "$env_file" > "$staged"
  printf '%s\n' 'VIKUNJA_HERMES_BOT_STATUS=manual' >> "$staged"
  mv "$staged" "$env_file"
  out=$(printf '%s\n' 'CurrentPassword123' | \
    HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_ASSUME_INTERACTIVE=1 FAKE_DOCKER_READ_STDIN=0 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1 || true)
  env=$(cat "$env_file")
  rm -rf "$tmp"
  [[ "$out" == *"Current Vikunja password for massimo"* ]] &&
    [[ "$out" != *"CurrentPassword123"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_BOT_STATUS=exists"* ]] &&
    [[ "$env" == *"VIKUNJA_HERMES_PROJECT_ACCESS_STATUS=verified"* ]] &&
    [[ "$env" != *"CurrentPassword123"* ]]
}

test_workspace_setup_prompts_for_existing_n8n_password() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env_file staged out env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=InitialPassword123 \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com SPARK_WORKSPACE_N8N_PASSWORD=secret456 \
    FAKE_N8N_FOLDER_MARKER="${tmp}/n8n.folder" FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  staged="${env_file}.staged"
  grep -v -E '^N8N_HERMES_FOLDER_(ID|STATUS)=' "$env_file" > "$staged"
  printf '%s\n' 'N8N_HERMES_FOLDER_ID=' 'N8N_HERMES_FOLDER_STATUS=manual' >> "$staged"
  mv "$staged" "$env_file"
  rm -f "${tmp}/n8n.folder"
  out=$(printf '%s\n' 'CurrentN8nPassword123' | \
    HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_ASSUME_INTERACTIVE=1 FAKE_DOCKER_READ_STDIN=0 \
    FAKE_N8N_FOLDER_DB_MATCH=0 FAKE_N8N_FOLDER_MARKER="${tmp}/n8n.folder" \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1 || true)
  env=$(cat "$env_file")
  rm -rf "$tmp"
  [[ "$out" == *"Current n8n password for m@example.com"* ]] &&
    [[ "$out" != *"CurrentN8nPassword123"* ]] &&
    [[ "$env" == *"N8N_HERMES_FOLDER_STATUS=created"* ]] &&
    [[ "$env" != *"CurrentN8nPassword123"* ]]
}

test_workspace_credentials_command_removed() {
  local out status
  set +e
  out=$("$SPARK" ws credentials 2>&1)
  status=$?
  set -e
  [[ "$status" -ne 0 ]] && [[ "$out" == *"Unknown ws command: credentials"* ]] &&
    [[ "$("$SPARK" ws help 2>&1)" != *"credentials"* ]]
}

test_workspace_setup_rejects_removed_smtp() {
  local out status help
  set +e
  out=$("$SPARK" ws setup --task-manager vikunja --smtp 2>&1)
  status=$?
  set -e
  help=$("$SPARK" ws setup --task-manager vikunja --help 2>&1)
  [[ "$status" -ne 0 ]] && [[ "$out" == *"SMTP support was removed"* ]] &&
    [[ "$out" == *"spark ws recover vikunja|n8n"* ]] && [[ "$help" != *"--smtp"* ]]
}

test_workspace_setup_removes_legacy_smtp() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out config env vikunja_env n8n_env backup
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  config="${tmp}/home/.config/spark/workspace"
  printf '%s\n' 'WORKSPACE_SMTP_PASSWORD=legacy-secret' >> "${config}/secrets.env"
  printf '%s\n' 'VIKUNJA_MAILER_PASSWORD=legacy-secret' >> "${config}/vikunja.env"
  printf '%s\n' 'N8N_SMTP_PASS=legacy-secret' >> "${config}/n8n.env"
  cp "${config}/n8n.env" "${config}/n8n.env.bak.legacy"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1 || true)
  env=$(cat "${config}/secrets.env")
  vikunja_env=$(cat "${config}/vikunja.env")
  n8n_env=$(cat "${config}/n8n.env")
  backup=$(cat "${config}/n8n.env.bak.legacy")
  rm -rf "$tmp"
  [[ "$out" == *"Removed legacy SMTP configuration and credentials"* ]] &&
    [[ "$env$vikunja_env$n8n_env$backup" != *"legacy-secret"* ]]
}

test_workspace_recover_vikunja() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out pager password config calls stored user_list
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  cat > "${fake_bin}/less" <<'EOF'
#!/usr/bin/env bash
cat > "${FAKE_LESS_OUTPUT_FILE}"
EOF
  chmod +x "${fake_bin}/less"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  user_list='┌────┬──────────┬─────────────────┬────────┐\n│ ID │ USERNAME │      EMAIL      │ STATUS │\n├────┼──────────┼─────────────────┼────────┤\n│ 1  │ massimo  │ m@example.com   │ Active │\n└────┴──────────┴─────────────────┴────────┘\n'
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_FORCE_PAGER=1 FAKE_LESS_OUTPUT_FILE="${tmp}/pager" \
    FAKE_VIKUNJA_USER_LIST="$user_list" FAKE_COMPOSE_EXEC_FILE="${tmp}/calls" \
    "$SPARK" ws recover vikunja --yes 2>&1)
  pager=$(cat "${tmp}/pager")
  password=$(sed -n 's/^    password: //p' <<< "$pager")
  config="${tmp}/home/.config/spark/workspace"
  calls=$(cat "${tmp}/calls")
  stored=$(cat "${config}/secrets.env" "${config}/vikunja.env" "${config}/n8n.env")
  rm -rf "$tmp"
  [[ "$out" == *"Vikunja access recovered for m@example.com"* ]] &&
    [[ "$calls" == *"user reset-password 1 -d -p"* ]] &&
    [[ -n "$password" ]] && [[ "$stored" != *"$password"* ]] &&
    [[ "$pager" == *"Press q to close."* ]] && [[ "$out" != *"password: $password"* ]]
}

test_workspace_recover_n8n() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out password config calls n8n_env login_count
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_WAIT_SLEEP=0 FAKE_COMPOSE_FILE="${tmp}/calls" \
    FAKE_N8N_LOGIN_COUNT_FILE="${tmp}/login-count" FAKE_N8N_LOGIN_FAIL_CALLS=1,3 \
    "$SPARK" ws recover n8n --yes 2>&1)
  password=$(sed -n 's/^    password: //p' <<< "$out")
  config="${tmp}/home/.config/spark/workspace"
  calls=$(cat "${tmp}/calls")
  n8n_env=$(cat "${config}/n8n.env")
  login_count=$(cat "${tmp}/login-count")
  rm -rf "$tmp"
  [[ "$out" == *"n8n access recovered for m@example.com"* ]] &&
    [[ $(grep -c 'force-recreate --no-deps n8n' <<< "$calls") -eq 2 ]] &&
    [[ "$calls" != *"user-management:reset"* ]] &&
    [[ "$login_count" -eq 4 ]] &&
    [[ "$n8n_env" != *"N8N_INSTANCE_OWNER_"* ]] &&
    [[ -n "$password" ]] && [[ "$n8n_env" != *"$password"* ]]
}

test_workspace_recover_n8n_fails_after_two_login_attempts() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status login_count
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_WAIT_SLEEP=0 FAKE_N8N_LOGIN_COUNT_FILE="${tmp}/login-count" \
    FAKE_N8N_LOGIN_FAIL_CALLS=1,2 "$SPARK" ws recover n8n --yes 2>&1)
  status=$?
  set -e
  login_count=$(cat "${tmp}/login-count")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$login_count" -eq 2 ]] &&
    [[ "$out" == *"n8n recovery did not complete cleanly"* ]]
}

test_workspace_recover_n8n_requires_supported_version() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_N8N_VERSION=2.16.9 "$SPARK" ws recover n8n --yes 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] && [[ "$out" == *"Update n8n to 2.17.0 or newer"* ]]
}

test_workspace_setup_repairs_polluted_required_env_values() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env_file env out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  grep -Ev '^(VIKUNJA_HUMAN_USERNAME|VIKUNJA_HUMAN_EMAIL|N8N_BASIC_AUTH_USER|N8N_BASIC_AUTH_PASSWORD|N8N_OWNER_FIRST_NAME)=' "$env_file" > "${env_file}.tmp"
  cat >> "${env_file}.tmp" <<'EOF_ENV'
VIKUNJA_HUMAN_USERNAME=  ✗ Vikunja human username is required
VIKUNJA_HUMAN_EMAIL=  ✗ Vikunja human email is required
N8N_BASIC_AUTH_USER=  ✗ n8n admin email is required
N8N_BASIC_AUTH_PASSWORD=  ✗ n8n admin/basic-auth password is required
N8N_OWNER_FIRST_NAME=  ✗ Vikunja human username is required
EOF_ENV
  mv "${env_file}.tmp" "$env_file"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha 2>&1 || true)
  env=$(cat "$env_file")
  rm -rf "$tmp"
  [[ "$out" == *"Ignoring invalid stored Vikunja human username"* ]] &&
    [[ "$env" == *"VIKUNJA_HUMAN_USERNAME=massimo"* ]] &&
    [[ "$env" == *"VIKUNJA_HUMAN_EMAIL=m@example.com"* ]] &&
    [[ "$env" == *"N8N_BASIC_AUTH_USER=m@example.com"* ]] &&
    [[ "$env" == *"N8N_OWNER_FIRST_NAME=massimo"* ]] &&
    [[ "$env" != *"✗"* ]] &&
    [[ "$env" != *"is required"* ]]
}

test_workspace_setup_cleans_polluted_env_before_missing_value_abort() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env_file env out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  mkdir -p "$(dirname "$env_file")"
  cat > "$env_file" <<'EOF_ENV'
HERMES_MODEL=Org/Alpha
VIKUNJA_HUMAN_USERNAME=  ✗ Vikunja human username is required
VIKUNJA_HUMAN_EMAIL=  ✗ Vikunja human email is required
N8N_BASIC_AUTH_USER=  ✗ n8n admin email is required
N8N_BASIC_AUTH_PASSWORD=  ✗ n8n admin/basic-auth password is required
N8N_OWNER_FIRST_NAME=  ✗ Vikunja human username is required
EOF_ENV
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha </dev/null 2>&1)
  status=$?
  set -e
  env=$(cat "$env_file")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Removed legacy stored interactive-user credentials"* ]] &&
    [[ "$out" == *"Workspace username is required"* ]] &&
    [[ "$env" != *"✗"* ]] &&
    [[ "$env" != *"is required"* ]]
}

test_workspace_remote_delegates() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_REMOTE_SPARK_VERSION="$SPARK_VERSION" \
    "$SPARK" ws setup --task-manager vikunja --check --remote me@10.0.0.5 --model Org/Alpha \
      --tailscale-mode ports --postgres-image postgres:18.1 \
      --vikunja-image vikunja/vikunja:1.2.3 --n8n-image docker.n8n.io/n8nio/n8n:1.100.0 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Installed spark CLI v${SPARK_VERSION}"* ]] && [[ "$out" == *"remote workspace with opts ok"* ]]
}

test_workspace_remote_delegates_credentials() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_REMOTE_SPARK_VERSION="$SPARK_VERSION" \
    "$SPARK" ws setup --task-manager vikunja --yes --remote me@10.0.0.5 --model Org/Alpha \
      --tailscale-mode ports --postgres-image postgres:18.1 \
      --vikunja-image vikunja/vikunja:1.2.3 --n8n-image docker.n8n.io/n8nio/n8n:1.100.0 \
      --vikunja-username massimo --vikunja-email m@example.com --vikunja-password secret123 \
      --n8n-email m@example.com --n8n-password secret123 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Installed spark CLI v${SPARK_VERSION}"* ]] && [[ "$out" == *"remote workspace with creds ok"* ]]
}

test_workspace_remote_check_does_not_forward_credentials() {
  local tmp fake_bin out script
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_REMOTE_SPARK_VERSION="$SPARK_VERSION" \
    FAKE_SSH_SCRIPT_FILE="${tmp}/remote-script.log" \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=n8n@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 \
    "$SPARK" ws setup --task-manager vikunja --check --remote me@10.0.0.5 --model Org/Alpha \
      --tailscale-mode ports --postgres-image postgres:18.1 \
      --vikunja-image vikunja/vikunja:1.2.3 --n8n-image docker.n8n.io/n8nio/n8n:1.100.0 2>&1 || true)
  script=$(cat "${tmp}/remote-script.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$out" == *"remote workspace with opts ok"* ]] &&
    [[ "$script" != $'export PATH=$HOME/.local/bin:$HOME/.cargo/bin:$PATH;\n'* ]] &&
    [[ "$script" != *"secret123"* ]] &&
    [[ "$script" != *"secret456"* ]] &&
    [[ "$script" != *"SPARK_WORKSPACE_VIKUNJA_PASSWORD"* ]] &&
    [[ "$script" != *"SPARK_WORKSPACE_N8N_PASSWORD"* ]]
}

test_workspace_doctor_remote_delegates_doctor() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_REMOTE_SPARK_VERSION="$SPARK_VERSION" \
    "$SPARK" ws doctor --remote me@10.0.0.5 --model Org/Alpha 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Installed spark CLI v${SPARK_VERSION}"* ]] &&
    [[ "$out" == *"remote doctor ok"* ]] &&
    [[ "$out" != *"remote workspace ok"* ]]
}

test_workspace_doctor_remote_delegates_strict() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_REMOTE_SPARK_VERSION="$SPARK_VERSION" \
    "$SPARK" ws doctor --strict --remote me@10.0.0.5 --model Org/Alpha 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Installed spark CLI v${SPARK_VERSION}"* ]] &&
    [[ "$out" == *"remote strict doctor ok"* ]]
}

workspace_doctor_all_passed() {
  [[ "$1" =~ ([0-9]+)/([0-9]+)[[:space:]]checks[[:space:]]passed ]] &&
    [[ "${BASH_REMATCH[1]}" == "${BASH_REMATCH[2]}" ]]
}

test_workspace_doctor_checklist_passes() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 \
    SPARK_WORKSPACE_VIKUNJA_IMAGE=vikunja/vikunja:1.0.0 \
    SPARK_WORKSPACE_N8N_IMAGE=docker.n8n.io/n8nio/n8n:1.100.0 \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --verbose --model Org/Alpha 2>&1)
  rm -rf "$tmp"
    workspace_doctor_all_passed "$out" &&
    [[ "$out" == *"Configuration"* ]] &&
    [[ "$out" == *"Identity & recovery"* ]] &&
    [[ "$out" == *"Runtime services"* ]] &&
    [[ "$out" == *"Private access"* ]] &&
    [[ "$out" == *"Inference & agent"* ]] &&
    [[ "$out" == *"[x] Compose service running: postgres"* ]] &&
    [[ "$out" == *"[x] Interactive service passwords are not stored"* ]] &&
    [[ "$out" == *"[x] Scoped service env files exist and are 0600"* ]] &&
    [[ "$out" == *"[x] Docker Compose config is valid"* ]] &&
    [[ "$out" == *"[x] Compose uses scoped env files, not full secrets.env"* ]] &&
    [[ "$out" == *"[x] Compose image refs are recorded and used"* ]] &&
    [[ "$out" == *"[x] Compose applies runtime hardening and log rotation"* ]] &&
    [[ "$out" == *"[x] Shared Postgres initializes task manager and n8n DBs"* ]] &&
    [[ "$out" == *"[x] Vikunja HTTP endpoint ready"* ]] &&
    [[ "$out" == *"[x] n8n HTTP endpoint ready"* ]] &&
    [[ "$out" == *"[x] Workspace URLs configured"* ]] &&
    [[ "$out" == *"[x] Workspace technical secrets are unique per service"* ]] &&
    [[ "$out" == *"[x] Vikunja human user exists"* ]] &&
    [[ "$out" == *"[x] Vikunja bot-hermes exists"* ]] &&
    [[ "$out" == *"[x] Vikunja bot-hermes API token works"* ]] &&
    [[ "$out" == *"[x] Vikunja projects are shared with bot-hermes"* ]] &&
    [[ "$out" == *"[x] n8n hardened for private agent workflows"* ]] &&
    [[ "$out" == *"[x] n8n owner/admin ready"* ]] &&
    [[ "$out" == *"[x] n8n Hermes folder ready in Personal"* ]] &&
    [[ "$out" == *"[x] Tailscale supports selected private access mode"* ]] &&
    [[ "$out" == *"[x] Tailscale Services registered/authorized"* ]] &&
    [[ "$out" == *"[x] Tailscale Serve enabled"* ]] &&
    [[ "$out" == *"[x] Tailscale Service host advertised"* ]] &&
    [[ "$out" == *"[x] Tailscale local config maps tasks, n8n, hermes"* ]] &&
    [[ "$out" == *"[x] Tailscale mode is Services or ports"* ]] &&
    [[ "$out" == *"[x] Tailscale workspace URLs respond"* ]] &&
    [[ "$out" == *"[x] No workspace/gateway port is published on 0.0.0.0"* ]] &&
    [[ "$out" == *"[x] Host listeners for workspace/gateway are loopback-only"* ]] &&
    [[ "$out" == *"[x] Shared Postgres runtime has task manager and n8n roles/databases"* ]] &&
    [[ "$out" == *"[x] LiteLLM exposes Hermes model route"* ]] &&
    [[ "$out" == *"[x] LiteLLM Hermes route completes smoke request"* ]] &&
    [[ "$out" == *"[x] Vikunja internal doctor passes"* ]] &&
    [[ "$out" == *"[x] NemoHermes maintained release installed"* ]] &&
    [[ "$out" == *"[x] Hermes NemoClaw uses restricted policy and private dashboard/API ports"* ]] &&
    [[ "$out" == *"[x] Hermes local API is reachable"* ]] &&
    [[ "$out" == *"[x] NemoHermes sandbox doctor passes"* ]] &&
    [[ "$out" == *"[x] NemoHermes inference route uses selected LiteLLM model"* ]] &&
    [[ "$out" == *"[x] Hermes model supports automatic tool calling"* ]] &&
    [[ "$out" == *"[x] Hermes context fits the effective vLLM context"* ]] &&
    [[ "$out" == *"[x] Hermes output and reasoning limits are configured"* ]] &&
    [[ "$out" == *"[x] Hermes CLI uses the balanced local-model tool profile"* ]] &&
    [[ "$out" == *"[x] Hermes reaches Vikunja as bot-hermes"* ]] &&
    [[ "$out" == *"[x] Hermes dashboard URL is reachable"* ]]
}

test_workspace_doctor_flags_stale_nemohermes_release() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.0.55\nLatest maintained version: 0.0.78\nUpdate available:         yes' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --verbose --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] NemoHermes maintained release installed"* ]]
}

test_workspace_doctor_strict_checks_pinned_images() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 \
    SPARK_WORKSPACE_VIKUNJA_IMAGE=vikunja/vikunja:1.0.0 \
    SPARK_WORKSPACE_N8N_IMAGE=docker.n8n.io/n8nio/n8n:1.100.0 \
    FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --strict --verbose --model Org/Alpha 2>&1)
  rm -rf "$tmp"
  workspace_doctor_all_passed "$out" &&
    [[ "$out" == *"[x] Compose image refs are pinned for production"* ]] &&
    [[ "$out" != *"Hermes GitHub repo access verified"* ]] &&
    [[ "$out" != *"Hermes WhatsApp channel healthy"* ]]
}

test_workspace_doctor_strict_flags_latest_images() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --strict --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Compose image refs are pinned for production"* ]] &&
    [[ "$out" != *"Hermes GitHub repo access verified"* ]] &&
    [[ "$out" != *"Hermes WhatsApp channel healthy"* ]]
}

test_workspace_doctor_json() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --json --model Org/Alpha)
  rm -rf "$tmp"
  printf '%s' "$out" | jq -e '
    .ok == true and
    .passed == .total and
    .failed == 0 and
    .total == (.checks | length) and
    .model == "Org/Alpha" and
    ([.areas[] | select(.name == "Configuration" and .passed > 0 and .failed == 0)] | length == 1) and
    ([.areas[] | select(.name == "Identity & recovery" and .passed > 0 and .failed == 0)] | length == 1) and
    ([.areas[] | select(.name == "Resilience" and .passed > 0 and .failed == 0)] | length == 1) and
    ([.areas[] | select(.name == "Inference & agent" and .passed > 0 and .failed == 0)] | length == 1) and
    ([.checks[] | select(.label == "LiteLLM exposes Hermes model route" and .ok == true)] | length == 1) and
    ([.checks[] | select(.label == "LiteLLM exposes Hermes model route" and .category == "Inference & agent" and (.action | length > 0))] | length == 1) and
    ([.checks[] | select(.label == "LiteLLM Hermes route completes smoke request" and .ok == true)] | length == 1) and
    ([.checks[] | select(.label == "NemoHermes inference route uses selected LiteLLM model" and .ok == true)] | length == 1) and
    ([.checks[] | select(.label == "Hermes model supports automatic tool calling" and .ok == true)] | length == 1) and
    ([.checks[] | select(.label == "Hermes context fits the effective vLLM context" and .ok == true)] | length == 1) and
    ([.checks[] | select(.label == "Hermes output and reasoning limits are configured" and .ok == true)] | length == 1) and
    ([.checks[] | select(.label == "Hermes CLI uses the balanced local-model tool profile" and .ok == true)] | length == 1) and
    ([.checks[] | select(.label == "Hermes session store supports deletion" and .ok == true)] | length == 1) and
    ([.checks[] | select(.label == "Hermes reaches Vikunja as bot-hermes" and .ok == true)] | length == 1) and
    ([.checks[] | select(.label == "n8n Hermes folder ready in Personal" and .ok == true)] | length == 1) and
    ([.checks[] | select(.label == "Tailscale workspace URLs respond" and .ok == true)] | length == 1)
  ' >/dev/null
}

test_workspace_doctor_quiet_and_unconfigured_summary() {
  local tmp fake_bin out quiet_out status quiet_status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws doctor 2>&1)
  status=$?
  quiet_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws doctor --quiet 2>&1)
  quiet_status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 && "$quiet_status" -ne 0 && -z "$quiet_out" ]] &&
    [[ "$out" == *"0/1 checks passed"* ]] &&
    [[ "$out" == *"[ ] Workspace is configured"* ]] &&
    [[ "$out" != *"Config directory mode is 0700"* ]]
}

test_workspace_status_renders_containers_and_agent_workspace() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out verbose_out revision_line scoped_line
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_PS=$'NAME STATUS\nworkspace-n8n Up' \
    FAKE_NEMOHERMES_STATUS=$'Sandbox-scoped status for hermes:\n  Model: vllm/Org/Alpha\n  Agent: Hermes Agent\n\nSandbox:\n  Id: abc-123\n  Revision: 1\n\nPolicy:\nprivate policy detail' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws status 2>&1)
  verbose_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\nopenshell-hermes-test\n' \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"CapMap":{"services/tasks":[{"Name":"svc:tasks","Ports":["tcp:443"]}],"services/n8n":[{"Name":"svc:n8n","Ports":["tcp:443"]}],"services/hermes":[{"Name":"svc:hermes","Ports":["tcp:443"]}]}}}' \
    FAKE_COMPOSE_PS=$'NAME STATUS\nworkspace-n8n Up' \
    FAKE_NEMOHERMES_STATUS=$'Sandbox-scoped status for hermes:\n  Model: vllm/Org/Alpha\n  Agent: Hermes Agent\n\nSandbox:\n  Id: abc-123\n  Revision: 1\n\nPolicy:\nprivate policy detail' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws status --verbose 2>&1)
  revision_line=$(printf '%s\n' "$verbose_out" | grep -n 'Revision:' | cut -d: -f1)
  scoped_line=$(printf '%s\n' "$verbose_out" | grep -n 'Sandbox-scoped status' | cut -d: -f1)
  rm -rf "$tmp"
  [[ "$out" == *"spark ws status"* ]] &&
    [[ "$out" == *"Workspace services"* ]] &&
    [[ "$out" == *"Postgres"* && "$out" == *"Vikunja"* && "$out" == *"n8n"* && "$out" == *"Hermes"* ]] &&
    [[ "$out" == *"ready"* && "$out" == *"running"* ]] &&
    [[ "$out" == *"Agent workspace"* ]] &&
    [[ "$out" == *"Hermes model"* && "$out" == *"Org/Alpha"* ]] &&
    [[ "$out" == *"Private access"* && "$out" == *"ready"* ]] &&
    [[ "$out" == *"https://tasks.test-tailnet.ts.net"* ]] &&
    [[ "$out" != *"Workspace health"* ]] &&
    [[ "$out" != *"URLs:"* ]] &&
    [[ "$out" != *"LiteLLM"* ]] &&
    [[ "$out" != *"Policy:"* ]] &&
    [[ "$out" != *"Sandbox-scoped status"* ]] &&
    [[ "$out" != *"private policy detail"* ]] &&
    [[ "$verbose_out" == *"Policy:"* ]] &&
    [[ "$verbose_out" == *"private policy detail"* ]] &&
    [[ -n "$revision_line" && -n "$scoped_line" && "$scoped_line" -gt "$revision_line" ]]
}

test_workspace_status_json_quiet_and_containers() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin json quiet_out containers quiet_status status_json
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_min_workspace_config "${tmp}/home"
  cat > "${tmp}/home/.config/spark/workspace/secrets.env" <<'ENV'
WORKSPACE_TAILSCALE_MODE=services
HERMES_MODEL=Org/Alpha
VIKUNJA_URL=https://tasks.test-tailnet.ts.net
N8N_URL=https://n8n.test-tailnet.ts.net
HERMES_URL=https://hermes.test-tailnet.ts.net
ENV
  status_json='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"CapMap":{"services/tasks":[{"Name":"svc:tasks","Ports":["tcp:443"]}],"services/n8n":[{"Name":"svc:n8n","Ports":["tcp:443"]}],"services/hermes":[{"Name":"svc:hermes","Ports":["tcp:443"]}]}}}'
  json=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON="$status_json" FAKE_NAMES='openshell-hermes-test\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' "$SPARK" ws status --json)
  set +e
  quiet_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON="$status_json" FAKE_NAMES='openshell-hermes-test\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' "$SPARK" ws status --quiet 2>&1)
  quiet_status=$?
  set -e
  containers=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_NAMES='openshell-hermes-test\nspark-hermes-dashboard-proxy\n' \
    FAKE_COMPOSE_PS=$'NAME STATUS\nworkspace-n8n Up' "$SPARK" ws containers 2>&1)
  rm -rf "$tmp"
  printf '%s' "$json" | jq -e '
    .ok == true and .access == "ready" and .services.vikunja.state == "ready" and
    .services.n8n.state == "ready" and .services.hermes.state == "ready"
  ' >/dev/null &&
    [[ "$quiet_status" -eq 0 && -z "$quiet_out" ]] &&
    [[ "$containers" == *"spark ws containers"* ]] &&
    [[ "$containers" == *"workspace-n8n Up"* ]] &&
    [[ "$containers" == *"openshell-hermes-test"* ]]
}

test_workspace_doctor_flags_public_host_listener() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_SS_LISTEN='LISTEN 0 4096 0.0.0.0:3456 0.0.0.0:*\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Host listeners for workspace/gateway are loopback-only"* ]]
}

test_workspace_doctor_rejects_public_bind_addr_allowlist() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  while IFS= read -r line; do
    case "$line" in
      WORKSPACE_TAILSCALE_BIND_ADDR=*) printf '%s\n' 'WORKSPACE_TAILSCALE_BIND_ADDR=0.0.0.0' ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$env_file" > "${env_file}.tmp"
  mv "${env_file}.tmp" "$env_file"
  chmod 600 "$env_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_SS_LISTEN='LISTEN 0 4096 0.0.0.0:3456 0.0.0.0:*\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Host listeners for workspace/gateway are loopback-only"* ]]
}

test_workspace_doctor_rejects_non_tailscale_host_listener_allowlist() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha --tailscale-mode ports >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  while IFS= read -r line; do
    case "$line" in
      WORKSPACE_TAILSCALE_BIND_ADDR=*) printf '%s\n' 'WORKSPACE_TAILSCALE_BIND_ADDR=192.168.1.10' ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$env_file" > "${env_file}.tmp"
  mv "${env_file}.tmp" "$env_file"
  chmod 600 "$env_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_IP=100.64.0.10 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"]}}' \
    FAKE_NAMES='spark-litellm\n' FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_SS_LISTEN='LISTEN 0 4096 192.168.1.10:3456 0.0.0.0:*\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Host listeners for workspace/gateway are loopback-only"* ]]
}

test_workspace_doctor_rejects_public_compose_bind() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file compose_file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  compose_file="${tmp}/home/.config/spark/workspace/docker-compose.yml"
  while IFS= read -r line; do
    case "$line" in
      WORKSPACE_TAILSCALE_MODE=*) printf '%s\n' 'WORKSPACE_TAILSCALE_MODE=ports' ;;
      WORKSPACE_TAILSCALE_BIND_ADDR=*) printf '%s\n' 'WORKSPACE_TAILSCALE_BIND_ADDR=0.0.0.0' ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$env_file" > "${env_file}.tmp"
  mv "${env_file}.tmp" "$env_file"
  chmod 600 "$env_file"
  while IFS= read -r line; do
    case "$line" in
      *"127.0.0.1:3456:3456"*) printf '%s\n' '      - "0.0.0.0:3456:3456"' ;;
      *"127.0.0.1:5678:5678"*) printf '%s\n' '      - "0.0.0.0:5678:5678"' ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$compose_file" > "${compose_file}.tmp"
  mv "${compose_file}.tmp" "$compose_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Compose uses private host bindings only"* ]]
}

test_workspace_doctor_rejects_non_tailscale_ports_bind() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file compose_file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  compose_file="${tmp}/home/.config/spark/workspace/docker-compose.yml"
  while IFS= read -r line; do
    case "$line" in
      WORKSPACE_TAILSCALE_MODE=*) printf '%s\n' 'WORKSPACE_TAILSCALE_MODE=ports' ;;
      WORKSPACE_TAILSCALE_BIND_ADDR=*) printf '%s\n' 'WORKSPACE_TAILSCALE_BIND_ADDR=192.168.1.10' ;;
      WORKSPACE_TAILSCALE_DNS_NAME=*) printf '%s\n' 'WORKSPACE_TAILSCALE_DNS_NAME=sparkbox.test-tailnet.ts.net' ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$env_file" > "${env_file}.tmp"
  mv "${env_file}.tmp" "$env_file"
  chmod 600 "$env_file"
  while IFS= read -r line; do
    case "$line" in
      *"127.0.0.1:3456:3456"*) printf '%s\n' '      - "192.168.1.10:3456:3456"' ;;
      *"127.0.0.1:5678:5678"*) printf '%s\n' '      - "192.168.1.10:5678:5678"' ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$compose_file" > "${compose_file}.tmp"
  mv "${compose_file}.tmp" "$compose_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_IP=100.64.0.10 \
    FAKE_NAMES='spark-litellm\n' FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Compose uses private host bindings only"* ]] &&
    [[ "$out" == *"[ ] Tailscale local config maps vikunja, n8n, hermes"* ]]
}

test_workspace_doctor_flags_public_docker_port() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_DOCKER_PORTS='[::]:3456->3456/tcp\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] No workspace/gateway port is published on 0.0.0.0"* ]]
}

test_workspace_doctor_flags_vikunja_doctor_failure() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_VIKUNJA_DOCTOR_EXIT=1 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Vikunja internal doctor passes"* ]]
}

test_workspace_doctor_accepts_writable_vikunja_group_mismatch() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status doctor_output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  doctor_output=$'  ✗ Ownership match: directory owned by gid 1000 but Vikunja process is not a member of that group\n  ✓ Writable: yes\n\n1 check(s) failed\n'
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_VIKUNJA_DOCTOR_EXIT=1 FAKE_VIKUNJA_DOCTOR_OUTPUT="$doctor_output" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --verbose --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$out" == *"[x] Vikunja internal doctor passes"* ]]
}

test_workspace_doctor_flags_stale_vikunja_token_status() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_VIKUNJA_USER_EXIT=1 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Vikunja bot-hermes API token works"* ]]
}

test_workspace_doctor_requires_vikunja_user_and_email_same_row() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_VIKUNJA_USER_LIST='| 1 | massimo | other@example.com | active |\n| 2 | other | m@example.com | active |\n| 3 | hermes | hermes@spark.invalid | active |\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Vikunja human user exists"* ]]
}

test_workspace_doctor_rejects_vikunja_user_substring_match() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_VIKUNJA_USER_LIST='| 1 | massimox | m@example.com | active |\n| 2 | hermes | hermes@spark.invalid | active |\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Vikunja human user exists"* ]]
}

test_workspace_doctor_rejects_manual_localhost_urls() {
  local tmp fake_bin out status env_file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_min_workspace_config "${tmp}/home"
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  cat > "$env_file" <<EOF
VIKUNJA_URL=http://127.0.0.1:3456
N8N_URL=http://127.0.0.1:5678
HERMES_URL=http://127.0.0.1:18789
WORKSPACE_TAILSCALE_MODE=manual
EOF
  chmod 600 "$env_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Workspace URLs configured"* ]]
}

test_workspace_doctor_flags_public_config_dir() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  chmod 755 "${tmp}/home/.config/spark/workspace"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Config directory mode is 0700"* ]]
}

test_workspace_doctor_flags_stale_service_urls() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file tmp_env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/n8n.env"
  tmp_env="${env_file}.tmp"
  while IFS= read -r line; do
    case "$line" in
      N8N_EDITOR_BASE_URL=*) printf '%s\n' 'N8N_EDITOR_BASE_URL=https://old.example.invalid' ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$env_file" > "$tmp_env"
  mv "$tmp_env" "$env_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Workspace URLs configured"* ]]
}

test_workspace_doctor_rejects_wrong_tailnet_urls() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  for file in \
    "${tmp}/home/.config/spark/workspace/secrets.env" \
    "${tmp}/home/.config/spark/workspace/vikunja.env" \
    "${tmp}/home/.config/spark/workspace/n8n.env"; do
    while IFS= read -r line; do
      printf '%s\n' "${line//test-tailnet.ts.net/other-tailnet.ts.net}"
    done < "$file" > "${file}.tmp"
    mv "${file}.tmp" "$file"
    chmod 600 "$file"
  done
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Workspace URLs configured"* ]] &&
    [[ "$out" == *"[ ] Tailscale workspace URLs respond"* ]]
}

test_workspace_doctor_rejects_stale_ports_urls() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha --tailscale-mode ports >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  while IFS= read -r line; do
    case "$line" in
      HERMES_URL=*) printf '%s\n' 'HERMES_URL=http://oldbox.test-tailnet.ts.net:18789' ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$env_file" > "${env_file}.tmp"
  mv "${env_file}.tmp" "$env_file"
  chmod 600 "$env_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_IP=100.64.0.10 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"]}}' \
    FAKE_NAMES='spark-litellm\n' FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Workspace URLs configured"* ]] &&
    [[ "$out" == *"[ ] Tailscale workspace URLs respond"* ]]
}

test_workspace_doctor_rejects_stale_ports_dns_name() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"]}}' \
    FAKE_TAILSCALE_IP=100.64.0.10 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha --tailscale-mode ports >/dev/null 2>&1 || true
  for file in \
    "${tmp}/home/.config/spark/workspace/secrets.env" \
    "${tmp}/home/.config/spark/workspace/vikunja.env" \
    "${tmp}/home/.config/spark/workspace/n8n.env"; do
    while IFS= read -r line; do
      printf '%s\n' "${line//sparkbox.test-tailnet.ts.net/oldbox.test-tailnet.ts.net}"
    done < "$file" > "${file}.tmp"
    mv "${file}.tmp" "$file"
    chmod 600 "$file"
  done
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_IP=100.64.0.10 \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"]}}' \
    FAKE_NAMES='spark-litellm\n' FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Workspace URLs configured"* ]] &&
    [[ "$out" == *"[ ] Tailscale local config maps vikunja, n8n, hermes"* ]] &&
    [[ "$out" == *"[ ] Tailscale workspace URLs respond"* ]]
}

test_workspace_doctor_flags_stale_n8n_owner_status() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  grep -v '^N8N_OWNER_SETUP_STATUS=' "${tmp}/home/.config/spark/workspace/secrets.env" > "${tmp}/owner-status.env"
  printf '%s\n' 'N8N_OWNER_SETUP_STATUS=manual' >> "${tmp}/owner-status.env"
  mv "${tmp}/owner-status.env" "${tmp}/home/.config/spark/workspace/secrets.env"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] n8n owner/admin ready"* ]]
}

test_workspace_doctor_flags_stored_human_password() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  printf '%s\n' 'VIKUNJA_HUMAN_PASSWORD=secret123' >> "${tmp}/home/.config/spark/workspace/secrets.env"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Interactive service passwords are not stored"* ]]
}

test_workspace_doctor_flags_duplicate_credentials() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file secret
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/secrets.env"
  secret=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$env_file")
  SECRET="$secret" awk '
    /^VIKUNJA_DATABASE_PASSWORD=/ { print "VIKUNJA_DATABASE_PASSWORD=" ENVIRON["SECRET"]; next }
    { print }
  ' "$env_file" > "${env_file}.tmp"
  mv "${env_file}.tmp" "$env_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Workspace technical secrets are unique per service"* ]]
}

test_workspace_doctor_flags_invalid_secrets_env() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  printf '%s\n' 'not a valid env line' >> "${tmp}/home/.config/spark/workspace/secrets.env"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Secrets env syntax is valid"* ]]
}

test_workspace_doctor_flags_invalid_service_env() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  printf '%s\n' 'N8N_PROTOCOL=http' >> "${tmp}/home/.config/spark/workspace/n8n.env"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Scoped service env syntax is valid"* ]]
}

test_workspace_doctor_flags_wrong_n8n_cookie_mode() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status env_file tmp_env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env_file="${tmp}/home/.config/spark/workspace/n8n.env"
  tmp_env="${env_file}.tmp"
  while IFS= read -r line; do
    case "$line" in
      N8N_SECURE_COOKIE=*) printf '%s\n' 'N8N_SECURE_COOKIE=false' ;;
      *) printf '%s\n' "$line" ;;
    esac
  done < "$env_file" > "$tmp_env"
  mv "$tmp_env" "$env_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] n8n hardened for private agent workflows"* ]]
}

test_workspace_doctor_flags_non_idempotent_postgres_init() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status init_file
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  init_file="${tmp}/home/.config/spark/workspace/init-db.sh"
  cat > "$init_file" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
psql --username "${POSTGRES_USER}" --dbname "${POSTGRES_DB}" <<'SQL'
CREATE USER vikunja;
CREATE DATABASE vikunja OWNER vikunja;
CREATE USER n8n;
CREATE DATABASE n8n OWNER n8n;
SQL
EOF
  chmod 700 "$init_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Shared Postgres initializes Vikunja and n8n DBs"* ]]
}

test_workspace_doctor_flags_missing_postgres_runtime_db() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_PG_DB_N8N=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Shared Postgres runtime has Vikunja and n8n roles/databases"* ]]
}

test_workspace_doctor_flags_missing_litellm_route() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_LITELLM_MODELS='{"data":[{"id":"vllm/Other"}]}' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] LiteLLM exposes Hermes model route"* ]]
}

test_workspace_doctor_flags_litellm_smoke_failure() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_LITELLM_SMOKE_EXIT=22 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] LiteLLM Hermes route completes smoke request"* ]]
}

test_workspace_doctor_flags_wrong_nemohermes_route() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_NEMOHERMES_INFERENCE_JSON='{"provider":"compatible-endpoint","model":"vllm/Other"}' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] NemoHermes inference route uses selected LiteLLM model"* ]]
}

test_workspace_doctor_flags_split_hermes_model_config() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_HERMES_CONFIG_MODEL='vllm/Other' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Hermes config model matches selected LiteLLM route"* ]]
}

test_workspace_doctor_flags_wrong_main_target() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status config
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  config="${tmp}/home/.config/spark/gateway.json"
  jq '.main.model = "Org/Other"' "$config" > "${config}.tmp" && mv "${config}.tmp" "$config"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] LiteLLM main alias targets selected physical model"* ]]
}

test_workspace_doctor_flags_nemohermes_doctor_failure() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_HERMES_LOCAL_API_EXIT=7 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Hermes local API is reachable"* ]] &&
    [[ "$out" == *"[ ] NemoHermes sandbox doctor passes"* ]]
}

test_workspace_doctor_flags_mcp_drift_and_dead_forwards() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_OPENSHELL_FORWARDS_READY=0 \
    FAKE_DOCKER_LOGS='[SECURITY] HERMES_MCP_CONFIG_DRIFT: rebuild required\n' \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\nopenshell-hermes-test\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --json --model Org/Alpha 2>/dev/null)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$(jq -r '.checks[] | select(.id == "hermes_mcp_configuration_matches_nemoclaw_registry") | .ok' <<< "$out")" == false ]] &&
    [[ "$(jq -r '.checks[] | select(.id == "hermes_openshell_forwards_are_alive") | .ok' <<< "$out")" == false ]]
}

test_workspace_doctor_flags_missing_tailscale_service_registration() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"],"CapMap":{"services/tasks":[{"Name":"svc:tasks","Ports":["tcp:443"]}],"services/n8n":[{"Name":"svc:n8n","Ports":["tcp:443"]}]}}}' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Tailscale Services registered/authorized"* ]]
}

test_workspace_doctor_flags_tailscale_serve_disabled() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  awk '
    /^WORKSPACE_TAILSCALE_LAST_ERROR=/ { print "WORKSPACE_TAILSCALE_LAST_ERROR=serve-disabled"; next }
    { print }
  ' "${tmp}/home/.config/spark/workspace/secrets.env" > "${tmp}/home/.config/spark/workspace/secrets.env.tmp"
  mv "${tmp}/home/.config/spark/workspace/secrets.env.tmp" "${tmp}/home/.config/spark/workspace/secrets.env"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Tailscale Serve enabled"* ]]
}

test_workspace_doctor_flags_tailscale_service_host_not_advertised() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  rm -f "${tmp}/home/.config/spark/workspace/dsh/state/test-serve"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_TAILSCALE_GET_CONFIG_EXIT=0 FAKE_TAILSCALE_SERVE_CONFIG='{"version":"0.0.1"}' \
    FAKE_TAILSCALE_STATUS_JSON='{"MagicDNSSuffix":"test-tailnet.ts.net.","Self":{"DNSName":"sparkbox.test-tailnet.ts.net.","TailscaleIPs":["100.64.0.10"],"CapMap":{"services/tasks":[{"Name":"svc:tasks","Ports":["tcp:443"]}],"services/n8n":[{"Name":"svc:n8n","Ports":["tcp:443"]}],"services/hermes":[{"Name":"svc:hermes","Ports":["tcp:443"]}]}}}' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Tailscale Service host advertised"* ]]
}

test_workspace_doctor_flags_wrong_nemoclaw_policy() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  perl -0pi -e 's/^HERMES_POLICY_TIER=restricted$/HERMES_POLICY_TIER=balanced/m' "${tmp}/home/.config/spark/workspace/secrets.env"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Hermes NemoClaw uses restricted policy and private dashboard/API ports"* ]]
}

test_workspace_doctor_flags_wrong_hermes_dashboard_url() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_TAILSCALE_HERMES_EXIT=7 \
    FAKE_NEMOHERMES_DASHBOARD_URL='http://127.0.0.1:9999' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Hermes dashboard URL is reachable"* ]]
}

test_workspace_doctor_flags_missing_tailscale_service_config() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_TAILSCALE_SERVE_CONFIG='svc:tasks 127.0.0.1:3456\nsvc:n8n 127.0.0.1:5678' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Tailscale local config maps vikunja, n8n, hermes"* ]]
}

test_workspace_doctor_flags_tailscale_funnel_enabled() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_TAILSCALE_FUNNEL_EXIT=0 \
    FAKE_TAILSCALE_FUNNEL_STATUS='https://tasks.example.com (Funnel on)\n' \
    FAKE_NAMES='spark-litellm\n' FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Tailscale Funnel disabled"* ]]
}

test_workspace_doctor_rejects_public_tailscale_service_target() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_TAILSCALE_SERVE_CONFIG='svc:tasks 0.0.0.0:3456\nsvc:n8n 127.0.0.1:5678\nsvc:hermes 127.0.0.1:18790' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Tailscale local config maps vikunja, n8n, hermes"* ]]
}

test_workspace_doctor_rejects_swapped_tailscale_service_ports() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_TAILSCALE_SERVE_CONFIG='svc:tasks 127.0.0.1:5678\nsvc:n8n 127.0.0.1:3456\nsvc:hermes 127.0.0.1:18790' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Tailscale local config maps vikunja, n8n, hermes"* ]]
}

test_workspace_doctor_accepts_multiline_tailscale_service_json() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out serve_config
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  serve_config=$'{
    "svc:tasks": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:3456" } } },
    "svc:n8n": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:5678" } } },
    "svc:hermes": { "Handlers": { "/": { "Proxy": "http://127.0.0.1:18790" } } }
  }'
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_TAILSCALE_SERVE_CONFIG="$serve_config" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --verbose --model Org/Alpha 2>&1)
  rm -rf "$tmp"
  workspace_doctor_all_passed "$out" &&
    [[ "$out" == *"[x] Tailscale local config maps vikunja, n8n, hermes"* ]]
}

test_workspace_doctor_accepts_tailscale_services_endpoint_json() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out serve_config
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  serve_config='{"version":"0.0.1","services":{"svc:tasks":{"endpoints":{"tcp:443":"http://127.0.0.1:3456"}},"svc:n8n":{"endpoints":{"tcp:443":"http://127.0.0.1:5678"}},"svc:hermes":{"endpoints":{"tcp:443":"http://127.0.0.1:18790"}}}}'
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_TAILSCALE_SERVE_CONFIG="$serve_config" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --verbose --model Org/Alpha 2>&1)
  rm -rf "$tmp"
  workspace_doctor_all_passed "$out" &&
    [[ "$out" == *"[x] Tailscale local config maps vikunja, n8n, hermes"* ]]
}

test_workspace_doctor_flags_invalid_compose_config() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_COMPOSE_CONFIG_EXIT=1 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Docker Compose config is valid"* ]]
}

test_workspace_doctor_flags_missing_runtime_hardening() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status compose_file tmp_compose
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  compose_file="${tmp}/home/.config/spark/workspace/docker-compose.yml"
  tmp_compose="${compose_file}.tmp"
  grep -v 'init: true' "$compose_file" > "$tmp_compose"
  mv "$tmp_compose" "$compose_file"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    FAKE_TAILSCALE_STATUS_EXIT=0 FAKE_NAMES='spark-litellm\n' \
    FAKE_COMPOSE_SERVICES='postgres\nvikunja\nn8n\n' \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws doctor --model Org/Alpha 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"[ ] Compose applies runtime hardening and log rotation"* ]]
}

test_workspace_backup_manifest_and_verify() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin manifest config_tgz checksums hermes_status nemoclaw_status out verify_out backup_dir
  local hermes_status_text nemoclaw_status_text
  local backup_mode manifest_mode config_mode checksums_mode
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup 2>&1)
  manifest=$(find "${tmp}/home/.local/share/spark/workspace/backups" -name manifest.env -print -quit 2>/dev/null)
  config_tgz=$(find "${tmp}/home/.local/share/spark/workspace/backups" -name workspace-config.tgz -print -quit 2>/dev/null)
  checksums=$(find "${tmp}/home/.local/share/spark/workspace/backups" -name checksums.sha256 -print -quit 2>/dev/null)
  backup_dir=$(dirname "$manifest")
  hermes_status="${backup_dir}/hermes-snapshot.status"
  nemoclaw_status="${backup_dir}/nemoclaw-backup.status"
  verify_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup --verify "$backup_dir" 2>&1)
  local manifest_text
  manifest_text=$(cat "$manifest" 2>/dev/null || echo "")
  hermes_status_text=$(cat "$hermes_status" 2>/dev/null || echo "")
  nemoclaw_status_text=$(cat "$nemoclaw_status" 2>/dev/null || echo "")
  backup_mode=$(stat -c '%a' "$backup_dir" 2>/dev/null || stat -f '%Lp' "$backup_dir" 2>/dev/null || echo "")
  manifest_mode=$(stat -c '%a' "$manifest" 2>/dev/null || stat -f '%Lp' "$manifest" 2>/dev/null || echo "")
  config_mode=$(stat -c '%a' "$config_tgz" 2>/dev/null || stat -f '%Lp' "$config_tgz" 2>/dev/null || echo "")
  checksums_mode=$(stat -c '%a' "$checksums" 2>/dev/null || stat -f '%Lp' "$checksums" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$out" == *"Backed up workspace config"* ]] &&
    [[ "$out" == *"Wrote backup checksums"* ]] &&
    [[ "$verify_out" == *"Backup verified"* ]] &&
    [[ -n "$manifest" ]] && [[ -n "$config_tgz" ]] && [[ -n "$checksums" ]] &&
    [[ "$backup_mode" == "700" ]] &&
    [[ "$manifest_mode" == "600" ]] &&
    [[ "$config_mode" == "600" ]] &&
    [[ "$checksums_mode" == "600" ]] &&
    [[ "$hermes_status_text" == "ok" ]] && [[ "$nemoclaw_status_text" == "ok" ]] &&
    [[ "$manifest_text" == *"WORKSPACE_CONFIG_STATUS=ok"* ]] &&
    [[ "$manifest_text" == *"VIKUNJA_DUMP_STATUS=ok"* ]] &&
    [[ "$manifest_text" == *"VIKUNJA_DB_STATUS=ok"* ]] &&
    [[ "$manifest_text" == *"N8N_DB_STATUS=ok"* ]] &&
    [[ "$manifest_text" == *"HERMES_SNAPSHOT_STATUS=ok"* ]] &&
    [[ "$manifest_text" == *"NEMOCLAW_BACKUP_ALL_STATUS=ok"* ]] &&
    [[ "$manifest_text" == *"CHECKSUMS_STATUS=ok"* ]]
}

test_workspace_backup_requires_config() {
  local tmp fake_bin out status mutated=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup 2>&1)
  status=$?
  set -e
  [[ -d "${tmp}/home/.local/share/spark/workspace/backups" ]] && mutated=1
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Workspace not configured"* ]] &&
    [[ "$mutated" -eq 0 ]]
}

test_workspace_backup_verify_rejects_extra_args() {
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup --verify "$tmp" extra 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Usage: spark ws backup --verify BACKUP_DIR"* ]]
}

test_workspace_logs_requires_config() {
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws logs vikunja 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Workspace not configured"* ]]
}

test_workspace_backup_verify_flags_missing_hermes_marker() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin manifest backup_dir out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup >/dev/null 2>&1 || true
  manifest=$(find "${tmp}/home/.local/share/spark/workspace/backups" -name manifest.env -print -quit 2>/dev/null)
  backup_dir=$(dirname "$manifest")
  rm -f "${backup_dir}/hermes-snapshot.status"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup --verify "$backup_dir" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"hermes-snapshot.status missing or empty"* ]]
}

test_workspace_backup_verify_flags_public_backup_file() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin manifest backup_dir out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup >/dev/null 2>&1 || true
  manifest=$(find "${tmp}/home/.local/share/spark/workspace/backups" -name manifest.env -print -quit 2>/dev/null)
  backup_dir=$(dirname "$manifest")
  chmod 644 "${backup_dir}/workspace-config.tgz"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup --verify "$backup_dir" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"workspace-config.tgz mode must be 0600"* ]]
}

test_workspace_backup_verify_flags_checksum_mismatch() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin manifest backup_dir out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup >/dev/null 2>&1 || true
  manifest=$(find "${tmp}/home/.local/share/spark/workspace/backups" -name manifest.env -print -quit 2>/dev/null)
  backup_dir=$(dirname "$manifest")
  printf '%s\n' 'corrupt' > "${backup_dir}/n8n.sql"
  chmod 600 "${backup_dir}/n8n.sql"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup --verify "$backup_dir" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Backup checksum mismatch: n8n.sql"* ]]
}

test_workspace_backup_verify_flags_missing_checksum_entry() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin manifest backup_dir checksums out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup >/dev/null 2>&1 || true
  manifest=$(find "${tmp}/home/.local/share/spark/workspace/backups" -name manifest.env -print -quit 2>/dev/null)
  backup_dir=$(dirname "$manifest")
  checksums="${backup_dir}/checksums.sha256"
  cp "${backup_dir}/n8n.sql" "${backup_dir}/n8nXsql"
  while IFS= read -r line; do
    printf '%s\n' "${line//n8n.sql/n8nXsql}"
  done < "$checksums" > "${checksums}.tmp"
  mv "${checksums}.tmp" "$checksums"
  chmod 600 "$checksums"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup --verify "$backup_dir" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Checksum entry missing: n8n.sql"* ]]
}

test_workspace_backup_verify_flags_unexpected_checksum_entry() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin manifest backup_dir checksums out status hash
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup >/dev/null 2>&1 || true
  manifest=$(find "${tmp}/home/.local/share/spark/workspace/backups" -name manifest.env -print -quit 2>/dev/null)
  backup_dir=$(dirname "$manifest")
  checksums="${backup_dir}/checksums.sha256"
  printf '%s\n' 'extra' > "${backup_dir}/extra.txt"
  chmod 600 "${backup_dir}/extra.txt"
  hash=$(sha256sum "${backup_dir}/extra.txt" 2>/dev/null | awk '{print $1}' || shasum -a 256 "${backup_dir}/extra.txt" | awk '{print $1}')
  printf '%s  extra.txt\n' "$hash" >> "$checksums"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws backup --verify "$backup_dir" 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Unexpected checksum entry: extra.txt"* ]]
}

test_workspace_removed_commands_are_unknown() {
  local tmp fake_bin out1 out2 out3 out4 out5 s1 s2 s3 s4 s5 mutated=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  set +e
  out1=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws github 2>&1); s1=$?
  out2=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws whatsapp 2>&1); s2=$?
  out3=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws vikunja-token 2>&1); s3=$?
  out4=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws n8n-owner 2>&1); s4=$?
  out5=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" ws workflows 2>&1); s5=$?
  set -e
  [[ -e "${tmp}/home/.config/spark/workspace/secrets.env" || -e "${tmp}/home/.config/spark/workspace/github-repos.txt" || -e "${tmp}/home/.config/spark/workspace/workflows" ]] && mutated=1
  rm -rf "$tmp"
  [[ "$s1" -ne 0 && "$s2" -ne 0 && "$s3" -ne 0 && "$s4" -ne 0 && "$s5" -ne 0 ]] &&
    [[ "$out1$out2$out3$out4$out5" == *"Unknown ws command"* ]] &&
    [[ "$mutated" -eq 0 ]]
}

test_workspace_setup_accepts_todoist_token() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env out status label_state skill
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  label_state="${tmp}/todoist-hermes-label"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 SPARK_WORKSPACE_HERMES_API_ATTEMPTS=1 \
    FAKE_HERMES_TODOIST_LABEL_STATE_FILE="$label_state" FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager todoist --yes --model Org/Alpha --token td_test 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  skill=$(cat "${tmp}/home/.config/spark/workspace/hermes-skills/todoist/SKILL.md" 2>/dev/null || echo "")
  [[ "$status" -eq 0 ]] && [[ "$out" == *"Workspace complete!"* ]] &&
    [[ "$env" == *"TODOIST_API_TOKEN=td_test"* ]] &&
    [[ "$env" == *"TODOIST_API_STATUS=verified"* ]] &&
    [[ -e "$label_state" ]] &&
    [[ "$skill" == *'Every task that Hermes changes must retain this label'* ]]
  status=$?
  rm -rf "$tmp"
  return "$status"
}

test_workspace_setup_fails_when_todoist_label_creation_fails() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env out status label_state
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  label_state="${tmp}/todoist-hermes-label"
  make_cached_model "${tmp}/home" "Org/Alpha"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 SPARK_WORKSPACE_HERMES_API_ATTEMPTS=1 \
    FAKE_HERMES_TODOIST_LABEL_STATE_FILE="$label_state" \
    FAKE_HERMES_TODOIST_LABEL_CREATE_EXIT=1 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager todoist --yes --model Org/Alpha --token td_test 2>&1)
  status=$?
  set -e
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Could not give Hermes verified Todoist API access"* ]] &&
    [[ "$env" == *"TODOIST_API_STATUS=pending"* ]] &&
    [[ ! -e "$label_state" ]]
}

test_workspace_setup_rejects_multiline_todoist_token() {
  local tmp fake_bin out status mutated=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    "$SPARK" ws setup --task-manager todoist --yes --model Org/Alpha --token $'td_test\nbad' 2>&1)
  status=$?
  set -e
  [[ -e "${tmp}/home/.config/spark/workspace/secrets.env" ]] && mutated=1
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Todoist API token is invalid or missing"* ]] &&
    [[ "$mutated" -eq 0 ]]
}

test_workspace_setup_rejects_removed_vikunja_token_flag() {
  local tmp fake_bin out status mutated=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha --vikunja-token vk_test 2>&1)
  status=$?
  set -e
  [[ -e "${tmp}/home/.config/spark/workspace/secrets.env" ]] && mutated=1
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$out" == *"Unknown ws setup flag: --vikunja-token"* ]] &&
    [[ "$mutated" -eq 0 ]]
}

test_workspace_setup_rerun_bootstraps_n8n_owner() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_N8N_LOGIN_EXIT=7 FAKE_N8N_LOGIN_AFTER_OWNER=1 FAKE_N8N_OWNER_MARKER="${tmp}/n8n.owner" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_VIKUNJA_PASSWORD=secret123 SPARK_WORKSPACE_N8N_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_PASSWORD=secret456 FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_N8N_LOGIN_EXIT=7 FAKE_N8N_LOGIN_AFTER_OWNER=1 FAKE_N8N_OWNER_MARKER="${tmp}/n8n.owner" \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$env" == *"N8N_OWNER_SETUP_STATUS=created"* || "$env" == *"N8N_OWNER_SETUP_STATUS=exists"* ]]
}

test_workspace_setup_uses_only_n8n_2x_login_field() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin env
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_cached_model "${tmp}/home" "Org/Alpha"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    SPARK_WORKSPACE_VIKUNJA_USERNAME=massimo SPARK_WORKSPACE_VIKUNJA_EMAIL=m@example.com \
    SPARK_WORKSPACE_N8N_EMAIL=m@example.com FAKE_TAILSCALE_STATUS_EXIT=0 \
    FAKE_N8N_LOGIN_REQUIRE_EMAIL_OR_LDAP=1 FAKE_N8N_LOGIN_FORBID_EMAIL_FIELD=1 \
    FAKE_MANAGED='spark-vllm-alpha\tOrg/Alpha\t8000\t1.0\t1.0\t0.0\n' \
    "$SPARK" ws setup --task-manager vikunja --yes --model Org/Alpha >/dev/null 2>&1 || true
  env=$(cat "${tmp}/home/.config/spark/workspace/secrets.env" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$env" == *"N8N_OWNER_SETUP_STATUS=exists"* ]]
}

test_workspace_n8n_hermes_folder_create_and_reuse() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin config env curl_calls post_count
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  config="${tmp}/home/.config/spark/workspace"
  mkdir -p "$config"
  printf '%s\n' 'WORKSPACE_TAILSCALE_MODE=services' > "${config}/secrets.env"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_N8N_FOLDERS=1 FAKE_N8N_FOLDER_MARKER="${tmp}/hermes.folder" \
    FAKE_CURL_FILE="${tmp}/curl.calls" \
    bash -c 'source "$1"; workspace_ensure_n8n_hermes_folder owner@example.com correct-password; workspace_ensure_n8n_hermes_folder owner@example.com ""' _ "$SPARK"
  env=$(cat "${config}/secrets.env")
  curl_calls=$(cat "${tmp}/curl.calls" 2>/dev/null || true)
  post_count=$(grep -c -- '-X POST.*:5678/rest/projects/personal-project-id/folders/' <<< "$curl_calls" || true)
  rm -rf "$tmp"
  [[ "$env" == *"N8N_HERMES_FOLDER_ID=hermes-folder-id"* ]] &&
    [[ "$env" == *"N8N_HERMES_FOLDER_STATUS=created"* ]] &&
    [[ "$post_count" -eq 1 ]]
}

test_workspace_n8n_hermes_folder_rejects_unsupported_license() {
  local tmp fake_bin config env curl_calls status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  config="${tmp}/home/.config/spark/workspace"
  mkdir -p "$config"
  printf '%s\n' 'WORKSPACE_TAILSCALE_MODE=services' > "${config}/secrets.env"
  set +e
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_N8N_FOLDERS=0 \
    FAKE_CURL_FILE="${tmp}/curl.calls" \
    bash -c 'source "$1"; workspace_ensure_n8n_hermes_folder owner@example.com ""' _ "$SPARK" >/dev/null 2>&1
  status=$?
  set -e
  env=$(cat "${config}/secrets.env")
  curl_calls=$(cat "${tmp}/curl.calls" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$env" == *$'N8N_HERMES_FOLDER_ID=\n'* ]] &&
    [[ "$env" == *"N8N_HERMES_FOLDER_STATUS=unsupported"* ]] &&
    [[ "$curl_calls" != *":5678/rest/projects/"* ]]
}

test_workspace_n8n_hermes_folder_refuses_duplicates() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin config env curl_calls status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  config="${tmp}/home/.config/spark/workspace"
  mkdir -p "$config"
  printf '%s\n' 'WORKSPACE_TAILSCALE_MODE=services' > "${config}/secrets.env"
  set +e
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_N8N_FOLDERS=1 \
    FAKE_N8N_FOLDERS_JSON='{"count":2,"data":[{"id":"one","name":"Hermes","parentFolderId":null},{"id":"two","name":"Hermes","parentFolderId":null}]}' \
    FAKE_CURL_FILE="${tmp}/curl.calls" \
    bash -c 'source "$1"; workspace_ensure_n8n_hermes_folder owner@example.com correct-password' _ "$SPARK" >/dev/null 2>&1
  status=$?
  set -e
  env=$(cat "${config}/secrets.env")
  curl_calls=$(cat "${tmp}/curl.calls" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] &&
    [[ "$env" == *"N8N_HERMES_FOLDER_STATUS=duplicate"* ]] &&
    [[ "$curl_calls" != *"-X POST"* ]]
}

# --- Doctor per backend ---
test_doctor_ollama_backend() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama SPARK_ACCEL=metal \
    FAKE_OLLAMA_UP=1 FAKE_OLLAMA_LIST="NAME\tID\tSIZE\tMOD\nqwen3:30b\tabc\t18\tGB\n" \
    "$SPARK" doctor --verbose 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"backend ollama"* ]] && [[ "$out" == *"Ollama API"* ]] &&
    [[ "$out" == *"reachable on port 11434"* ]] && [[ "$out" == *"Pulled models"* ]] &&
    [[ "$out" == *"1 found"* ]] && [[ "$out" != *"NGC"* ]]
}

# --- Ollama advisory (estimate at default ctx + warn/confirm) ---
test_ollama_oversized_warns_aborts() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(printf 'n\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama \
    SPARK_TOTAL_MEM_GB=121 SPARK_ASSUME_INTERACTIVE=1 FAKE_OLLAMA_UP=1 \
    FAKE_OLLAMA_LIST="NAME\tID\tSIZE\tMODIFIED\nbig:latest\tabc123\t200\tGB\n" \
    "$SPARK" run big:latest 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"offload layers to CPU"* ]] && [[ "$out" == *"Aborted"* ]] && [[ "$out" != *"ready via Ollama"* ]]
}

test_ollama_oversized_continue_yes() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama \
    SPARK_TOTAL_MEM_GB=121 SPARK_ASSUME_INTERACTIVE=1 FAKE_OLLAMA_UP=1 \
    FAKE_OLLAMA_LIST="NAME\tID\tSIZE\tMODIFIED\nbig:latest\tabc123\t200\tGB\n" \
    FAKE_OLLAMA_SHOW="block_count 80\nattention.head_count_kv 8\nattention.key_length 128\n" \
    "$SPARK" run big:latest 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"offload layers to CPU"* ]] && [[ "$out" == *"Model: ollama_chat/"* ]]
}

# --- Gateway networking per OS ---
# Write a minimal gateway config with the Ollama provider enabled.
write_ollama_gateway_config() {
  local home="$1"
  mkdir -p "${home}/.config/spark"
  printf '%s\n' '{"enabled":true,"port":4000,"providers":{"ollama":{"enabled":true,"models":["qwen3:30b"]}}}' \
    > "${home}/.config/spark/gateway.json"
}

test_gateway_ollama_route_mac() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin yaml dargs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  write_ollama_gateway_config "${tmp}/home"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_OS_OVERRIDE=Darwin \
    FAKE_DOCKER_ARGS_FILE="${tmp}/dargs.txt" \
    "$SPARK" gateway start >/dev/null 2>&1 || true
  yaml=$(cat "${tmp}/home/.config/spark/litellm_config.yaml" 2>/dev/null || echo "")
  dargs=$(cat "${tmp}/dargs.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$yaml" == *"ollama_chat/qwen3:30b"* ]] && [[ "$yaml" == *"host.docker.internal:11434"* ]] &&
    [[ "$dargs" == *"-p 127.0.0.1:4000:4000"* ]]
}

test_gateway_ollama_route_linux() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin yaml dargs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  write_ollama_gateway_config "${tmp}/home"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_OS_OVERRIDE=Linux \
    FAKE_DOCKER_ARGS_FILE="${tmp}/dargs.txt" \
    "$SPARK" gateway start >/dev/null 2>&1 || true
  yaml=$(cat "${tmp}/home/.config/spark/litellm_config.yaml" 2>/dev/null || echo "")
  dargs=$(cat "${tmp}/dargs.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$yaml" == *"ollama_chat/qwen3:30b"* ]] && [[ "$yaml" == *"http://localhost:11434"* ]] &&
    [[ "$dargs" == *"--network host"* ]] && [[ "$dargs" == *"--host 127.0.0.1"* ]]
}

# --- Compatibility validation ---
test_ollama_blocks_vllm_only_model() {
  local tmp fake_bin out rc
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama \
    "$SPARK" run RedHatAI/Qwen3-NVFP4 --dry-run 2>&1) && rc=0 || rc=$?
  rm -rf "$tmp"
  [[ "${rc:-0}" -ne 0 ]] && [[ "$out" == *"vLLM-only"* ]]
}

test_vllm_blocks_ollama_tag() {
  local tmp fake_bin out rc
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm \
    "$SPARK" run qwen3:30b --dry-run 2>&1) && rc=0 || rc=$?
  rm -rf "$tmp"
  [[ "${rc:-0}" -ne 0 ]] && [[ "$out" == *"Ollama model tag"* ]]
}

# --- Capacity: auto-fit max context before offering fp8 ---
# 30B: weights 14, KV@262K 24, need 41.0. Reserve 88 -> free 26: full context does
# not fit, so run auto-reduces to the largest 1024-aligned KV-auto context that fits.
RESERVE_85='spark-vllm-big\torg/big\t8000\t88.0\t73.0\t15.0\n'
RESERVE_FP8_ONLY='spark-vllm-big\torg/big\t8000\t98.8\t83.8\t15.0\n'

test_dryrun_shows_fit_options() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_MANAGED="$RESERVE_85" \
    "$SPARK" run Qwen/Qwen3-30B --dry-run </dev/null 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$out" == *"Using max context that fits now: 109568/262144 tokens"* ]] &&
    [[ "$out" == *"--max-model-len 109568"* ]] &&
    [[ "$out" == *"docker run"* ]]
}

test_dryrun_live_available_caps_auto_fit() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_RAM_AVAIL_GB=25 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_MANAGED="$RESERVE_85" \
    "$SPARK" run Qwen/Qwen3-30B --dry-run </dev/null 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$out" == *"Using max context that fits now: 99328/262144 tokens"* ]] &&
    [[ "$out" == *"--max-model-len 99328"* ]] &&
    [[ "$out" == *"docker run"* ]]
}

test_menu_choose_fp8_relaunches() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  printf '1\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_ASSUME_INTERACTIVE=1 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    FAKE_MANAGED="$RESERVE_FP8_ONLY" FAKE_DOCKER_ARGS_FILE="${tmp}/dargs.txt" \
    "$SPARK" run Qwen/Qwen3-30B >/dev/null 2>&1 || true
  dargs=$(cat "${tmp}/dargs.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$dargs" == *"--max-model-len 1024"* ]] && [[ "$dargs" == *"--kv-cache-dtype fp8"* ]]
}

test_menu_choose_auto_relaunches() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    FAKE_MANAGED="$RESERVE_85" FAKE_DOCKER_ARGS_FILE="${tmp}/dargs.txt" \
    "$SPARK" run Qwen/Qwen3-30B >/dev/null 2>&1 || true
  dargs=$(cat "${tmp}/dargs.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$dargs" == *"--max-model-len 109568"* ]] && [[ "$dargs" != *"--kv-cache-dtype fp8"* ]]
}

test_menu_cancel_aborts() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  out=$(printf '2\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_ASSUME_INTERACTIVE=1 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    FAKE_MANAGED="$RESERVE_FP8_ONLY" FAKE_DOCKER_ARGS_FILE="${tmp}/dargs.txt" \
    "$SPARK" run Qwen/Qwen3-30B 2>&1 || true)
  dargs=$(cat "${tmp}/dargs.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$out" == *"Aborted"* ]] && [[ -z "$dargs" ]]
}

test_autopull_menu_downloads_at_choice() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs weights downloaded
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"; mkdir -p "${tmp}/home"
  # Not downloaded; sized from metadata. Only a tiny fp8 context fits, so choose fp8 explicitly.
  printf '1\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 \
    SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    FAKE_MANAGED="$RESERVE_FP8_ONLY" FAKE_DOCKER_ARGS_FILE="${tmp}/dargs.txt" \
    "$SPARK" run Qwen/Qwen3-30B >/dev/null 2>&1 || true
  dargs=$(cat "${tmp}/dargs.txt" 2>/dev/null || echo "")
  weights="${tmp}/home/.cache/huggingface/hub/models--Qwen--Qwen3-30B/snapshots/1/model-00001-of-00001.safetensors"
  downloaded=0; [[ -f "$weights" ]] && downloaded=1
  rm -rf "$tmp"
  [[ "$downloaded" -eq 1 ]] && [[ "$dargs" == *"--max-model-len 1024"* ]] && [[ "$dargs" == *"--kv-cache-dtype fp8"* ]]
}

test_mem_override_suggests_mem() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_MANAGED="$RESERVE_85" \
    "$SPARK" run Qwen/Qwen3-30B --mem 0.9 </dev/null 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] && [[ "$out" == *"Available reservation ceiling: --mem 0.21"* ]] && [[ "$out" != *"--max-len"* ]]
}

test_mem_override_cannot_fit_weights() {
  local tmp fake_bin out status=0 config
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  config=$(jq '.num_parameters=160000000000' <<<"$KV_CONFIG")
  make_model "$tmp/home" Org/Huge "$config"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_MANAGED="$RESERVE_85" \
    "$SPARK" run Org/Huge --mem 0.9 </dev/null 2>&1) || status=$?
  rm -rf "$tmp"
  [[ "$status" -ne 0 && "$out" == *"Known weights and runtime need at least"* \
    && "$out" != *"Available reservation ceiling"* && "$out" != *"Fits with --mem"* ]]
}

test_mem_override_cannot_fit_bundle_overhead() {
  local tmp fake_bin out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  make_prepared_bundle "$tmp/bundle"
  jq 'del(.model_source,.initializer) | .resources.runtime_overhead_gb=30' \
    "$tmp/bundle/bundle.json" > "$tmp/new.json"
  mv "$tmp/new.json" "$tmp/bundle/bundle.json"
  make_model "$tmp/home" Org/Prepared "$KV_CONFIG" abcdef1
  HOME="$tmp/home" PATH="$fake_bin:$PATH" "$SPARK" bundle import "$tmp/bundle" >/dev/null 2>&1
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_MANAGED="$RESERVE_85" "$SPARK" run prepared-test --mem 0.9 --no-wait </dev/null 2>&1) || status=$?
  rm -rf "$tmp"
  [[ "$status" -ne 0 && "$out" == *"Known weights and runtime need at least 33.5 GB"* \
    && "$out" != *"Available reservation ceiling"* && "$out" != *"Fits with --mem"* ]]
}

test_mem_ceiling_rounds_down_and_preserves_alias() {
  local tmp fake_bin out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  make_model "$tmp/home" Org/Budget "$KV_CONFIG"
  mkdir -p "$tmp/home/.config/spark"
  printf '%s\n' '{"budget-alias":{"kind":"guided","backend":"vllm","model":"Org/Budget","run_args":["--mem","0.9"]}}' \
    > "$tmp/home/.config/spark/aliases.json"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_RAM_AVAIL_GB=87 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run budget-alias </dev/null 2>&1) || status=$?
  rm -rf "$tmp"
  [[ "$status" -ne 0 && "$out" == *"Available reservation ceiling: --mem 0.71"* \
    && "$out" == *"spark run budget-alias --mem 0.71"* \
    && "$out" != *"spark run Org/Budget --mem"* && "$out" != *"Fits with --mem"* ]]
}

# --- Per-container hard memory limit (--memory) ---
# 30B NEED 41.0 at 262K context.
test_mem_limit_present_unified() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    SPARK_SWAP_GB=64 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    "$SPARK" run Qwen/Qwen3-30B </dev/null >/dev/null 2>&1 || true
  dargs=$(cat "${tmp}/d.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  # --memory cap = NEED + WARMUP_HEADROOM (default 20): (41.0+20)×1024 = 62464 MiB.
  # --memory-swap = cap + provisioned swap (64G): 62464 + 65536 = 128000 MiB (lets the load peak
  # spill to swap instead of cgroup-OOMing mid-load).
  [[ "$dargs" == *"--memory 62464m"* ]] && [[ "$dargs" == *"--memory-swap 128000m"* ]]
}

test_mem_limit_absent_discrete() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-discrete \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    "$SPARK" run Qwen/Qwen3-30B </dev/null >/dev/null 2>&1 || true
  dargs=$(cat "${tmp}/d.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$dargs" == *"vllm serve"* ]] && [[ "$dargs" != *"--memory"* ]]
}

test_mem_limit_absent_with_flag() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    "$SPARK" run Qwen/Qwen3-30B --no-mem-limit </dev/null >/dev/null 2>&1 || true
  dargs=$(cat "${tmp}/d.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$dargs" == *"vllm serve"* ]] && [[ "$dargs" != *"--memory"* ]]
}

test_vllm_runs_as_host_user_with_user_cache() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs uid gid
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    "$SPARK" run Qwen/Qwen3-30B </dev/null >/dev/null 2>&1 || true
  dargs=$(cat "${tmp}/d.txt" 2>/dev/null || echo "")
  uid=$(id -u); gid=$(id -g)
  rm -rf "$tmp"
  [[ "$dargs" == *"--user ${uid}:${gid}"* ]] &&
    [[ "$dargs" == *"-e HOME=/tmp"* ]] &&
    [[ "$dargs" == *"-e HF_HOME=/tmp/huggingface"* ]] &&
    [[ "$dargs" == *"-e HF_HUB_CACHE=/tmp/huggingface/hub"* ]] &&
    [[ "$dargs" == *":/tmp/huggingface"* ]] &&
    [[ "$dargs" != *":/root/.cache/huggingface"* ]]
}

test_mem_limit_headroom_env() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  # SPARK_WARMUP_HEADROOM_GB=30: (41.0+30)×1024 = 72704 MiB.
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    SPARK_WARMUP_HEADROOM_GB=30 FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" "$SPARK" run Qwen/Qwen3-30B </dev/null >/dev/null 2>&1 || true
  dargs=$(cat "${tmp}/d.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$dargs" == *"--memory 72704m"* ]] && [[ "$dargs" != *"62464m"* ]]
}

# --- Adaptive supervised startup ---
# Default concurrency cap is 100 (replacing vLLM's 256) and is announced.
test_max_num_seqs_default() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    "$SPARK" run Qwen/Qwen3-30B </dev/null 2>&1 || true)
  dargs=$(cat "${tmp}/d.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$dargs" == *"--max-num-seqs 5"* ]] && [[ "$out" == *"up to 5 concurrent"* ]]
}

test_max_num_seqs_override() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    "$SPARK" run Qwen/Qwen3-30B --max-num-seqs 200 </dev/null >/dev/null 2>&1 || true
  dargs=$(cat "${tmp}/d.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$dargs" == *"--max-num-seqs 200"* ]] && [[ "$dargs" != *"--max-num-seqs 100"* ]]
}

# Hybrid/Mamba cache-block failure → auto-lower --max-num-seqs and retry, then serve.
test_startup_retry_mamba() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out last
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    FAKE_RETRY=mamba FAKE_MAMBA_N=2 \
    "$SPARK" run Qwen/Qwen3-30B </dev/null 2>&1 || true)
  last=$(grep '^run .*--label spark.managed=1' "${tmp}/d.txt" | tail -1 || true)
  local nruns; nruns=$(grep -c '^run .*--label spark.managed=1' "${tmp}/d.txt" 2>/dev/null || echo 0)
  rm -rf "$tmp"
  [[ "$nruns" -eq 2 ]] && [[ "$last" == *"--max-num-seqs 2"* ]] &&
    [[ "$last" == *"--restart unless-stopped"* ]] &&
    [[ "$out" == *"retrying with --max-num-seqs 2"* ]] && [[ "$out" == *"backend ready"* ]]
}

test_startup_retry_kv_memory() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out first last first_util last_util nruns
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    FAKE_RETRY=kv-memory \
    "$SPARK" run Qwen/Qwen3-30B </dev/null 2>&1 || true)
  first=$(grep '^run .*--label spark.managed=1' "${tmp}/d.txt" 2>/dev/null | head -1 || true)
  last=$(grep '^run .*--label spark.managed=1' "${tmp}/d.txt" 2>/dev/null | tail -1 || true)
  first_util=$(sed -n 's/.*--gpu-memory-utilization \([^ ]*\).*/\1/p' <<< "$first")
  last_util=$(sed -n 's/.*--gpu-memory-utilization \([^ ]*\).*/\1/p' <<< "$last")
  nruns=$(grep -c '^run .*--label spark.managed=1' "${tmp}/d.txt" 2>/dev/null || echo 0)
  rm -rf "$tmp"
  [[ "$nruns" -eq 2 ]] &&
    awk -v a="$first_util" -v b="$last_util" 'BEGIN { exit !(b > a) }' &&
    [[ "$out" == *"KV cache reservation too small"* ]] && [[ "$out" == *"backend ready"* ]]
}

# Warmup OOM → raise the cgroup margin (25%→50%) within the cap and retry.
test_startup_retry_oom() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out last
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    FAKE_RETRY=oom \
    "$SPARK" run Qwen/Qwen3-30B </dev/null 2>&1 || true)
  last=$(grep '^run .*--label spark.managed=1' "${tmp}/d.txt" | tail -1 || true)
  rm -rf "$tmp"
  # The warmup-OOM lever is now --enforce-eager (removes the CUDA-graph peak), not a margin bump.
  [[ "$last" == *"--enforce-eager"* ]] && [[ "$out" == *"--enforce-eager"* ]] && [[ "$out" == *"backend ready"* ]]
}

# An unrecognized startup crash aborts without retrying.
test_startup_unrecoverable_aborts() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out nruns
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    FAKE_STATE_STATUS=exited FAKE_DOCKER_LOGS="RuntimeError: unrelated fatal error" \
    "$SPARK" run Qwen/Qwen3-30B </dev/null 2>&1)
  set -e
  nruns=$(grep -c '^run .*--label spark.managed=1' "${tmp}/d.txt" 2>/dev/null || echo 0)
  rm -rf "$tmp"
  [[ "$nruns" -eq 1 ]] && [[ "$out" == *"failed to start"* ]]
}

test_startup_unrecoverable_stops_restart_loop() {
  local tmp out status=0
  tmp=$(mktemp -d)
  out=$(STOP_LOG="${tmp}/stopped" bash -c '
    source "$1"
    docker() {
      case "$*" in
        *State.Status*) printf "restarting\n" ;;
        *State.OOMKilled*) printf "false\n" ;;
        logs*) printf "RuntimeError: unrelated fatal error\n" ;;
        stop*) printf "%s\n" "$2" > "$STOP_LOG" ;;
        *) return 1 ;;
      esac
    }
    if await_startup spark-vllm-broken 8000 3; then :; else exit 1; fi
  ' _ "$SPARK") || status=$?
  [[ "$out" == "exit:other" && "$(cat "${tmp}/stopped" 2>/dev/null)" == "spark-vllm-broken" ]] || status=1
  rm -rf "$tmp"
  return "$status"
}

# --no-wait launches and returns without supervising.
test_startup_no_wait() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Qwen/Qwen3-30B --no-wait </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"started"* ]] && [[ "$out" != *"waiting for it to serve"* ]]
}

# A launch Docker keeps restarting looks "running" between crashes. The wait must notice the
# restarts, fail fast with the root cause, and stop the container instead of reporting success.
test_startup_crash_loop_fails_fast() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status=0 stops started elapsed ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  started=$SECONDS
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    FAKE_DOCKER_STOP_FILE="${tmp}/stops.log" SPARK_STARTUP_TIMEOUT=600 \
    FAKE_VLLM_READY=0 FAKE_STATE_STATUS=running FAKE_RESTART_COUNT=3 \
    FAKE_DOCKER_LOGS=$'INFO 11-25 10:00:01 [api_server.py:1] vLLM API server version 0.11\n(EngineCore_DP0 pid=77) ValueError: No available memory for the cache blocks. Try increasing `gpu_memory_utilization` when initializing the engine.\n(APIServer pid=1) RuntimeError: Engine core initialization failed. See root cause above.\nINFO 11-25 10:00:40 [api_server.py:1] vLLM API server version 0.11' \
    "$SPARK" run Qwen/Qwen3-30B --mem 0.13 --name demo-9b --port 8000 </dev/null 2>&1) || status=$?
  elapsed=$((SECONDS - started))
  stops=$(cat "${tmp}/stops.log" 2>/dev/null || true)
  [[ "$status" -ne 0 ]] || ok=1
  [[ "$elapsed" -lt 120 ]] || ok=1
  [[ "$(grep -c '^run .*--label spark.managed=1' "${tmp}/d.txt" 2>/dev/null || echo 0)" -eq 1 ]] || ok=1
  [[ "$out" == *"could not reserve KV cache memory"* && "$out" == *"Raise --mem above 0.13"* ]] || ok=1
  [[ "$out" == *"ValueError: No available memory for the cache blocks."* ]] || ok=1
  [[ "$out" == *"restarted it 3 times"* ]] || ok=1
  [[ "$out" == *"Stopped spark-vllm-demo-9b"* && "$out" == *"spark logs spark-vllm-demo-9b"* ]] || ok=1
  [[ "$stops" == *"stop spark-vllm-demo-9b"* ]] || ok=1
  [[ "$out" != *"backend ready"* && "$out" != *"' started."* ]] || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

# Same crash loop with an error Spark has no lever for: generic failure, same guarantees.
test_startup_crash_loop_unknown_error_reports_cause() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status=0 stops ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    FAKE_DOCKER_STOP_FILE="${tmp}/stops.log" SPARK_STARTUP_TIMEOUT=600 \
    FAKE_VLLM_READY=0 FAKE_STATE_STATUS=running FAKE_RESTART_COUNT=2 \
    FAKE_DOCKER_LOGS=$'Traceback (most recent call last):\nRuntimeError: CUDA driver exploded\nINFO starting again' \
    "$SPARK" run Qwen/Qwen3-30B --name broken </dev/null 2>&1) || status=$?
  stops=$(cat "${tmp}/stops.log" 2>/dev/null || true)
  [[ "$status" -ne 0 && "$out" == *"failed to start"* ]] || ok=1
  [[ "$out" == *"RuntimeError: CUDA driver exploded"* && "$out" == *"spark logs spark-vllm-broken"* ]] || ok=1
  [[ "$out" == *"Stopped spark-vllm-broken"* && "$stops" == *"stop spark-vllm-broken"* ]] || ok=1
  [[ "$out" != *"backend ready"* ]] || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

# The adaptive retries must also fire when the crash is only visible as a restart count, and a
# cgroup OOM that Docker already restarted (OOMKilled cleared) is recovered from the event stream.
test_startup_retries_survive_docker_restart() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status mode last nruns ok=0
  for mode in kv-memory mamba oom; do
    tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
    make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
    status=0
    out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
      FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
      FAKE_RETRY="$mode" FAKE_RETRY_VIA=restartcount FAKE_MAMBA_N=2 \
      "$SPARK" run Qwen/Qwen3-30B </dev/null 2>&1) || status=$?
    last=$(grep '^run .*--label spark.managed=1' "${tmp}/d.txt" 2>/dev/null | tail -1 || true)
    nruns=$(grep -c '^run .*--label spark.managed=1' "${tmp}/d.txt" 2>/dev/null || echo 0)
    rm -rf "$tmp"
    [[ "$status" -eq 0 && "$nruns" -eq 2 && "$out" == *"backend ready"* ]] || ok=1
    case "$mode" in
      kv-memory) [[ "$out" == *"KV cache reservation too small"* ]] || ok=1 ;;
      mamba) [[ "$last" == *"--max-num-seqs 2"* ]] || ok=1 ;;
      oom) [[ "$last" == *"--enforce-eager"* ]] || ok=1 ;;
    esac
  done
  [[ "$ok" == "0" ]]
}

test_await_startup_detects_restart_count() {
  local tmp out status=0
  tmp=$(mktemp -d)
  out=$(STOP_LOG="${tmp}/stopped" bash -c '
    source "$1"
    model_api_ready() { return 1; }
    docker() {
      case "$*" in
        *State.Status*) printf "running 4\n" ;;
        *State.OOMKilled*) printf "false\n" ;;
        logs*) printf "ValueError: No available memory for the cache blocks.\n" ;;
        stop*) printf "%s\n" "$2" > "$STOP_LOG" ;;
        *) return 1 ;;
      esac
    }
    if await_startup spark-vllm-loop 8000 600; then :; else exit 1; fi
  ' _ "$SPARK") || status=$?
  [[ "$out" == "exit:kv-memory" && "$(cat "${tmp}/stopped" 2>/dev/null)" == "spark-vllm-loop" ]] || status=1
  rm -rf "$tmp"
  return "$status"
}

# A container that stays up but never answers until the timeout is a failed launch, not a success.
test_startup_timeout_exits_nonzero() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status=0 stops ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    FAKE_DOCKER_STOP_FILE="${tmp}/stops.log" SPARK_STARTUP_TIMEOUT=2 SPARK_STARTUP_POLL_INTERVAL=1 \
    FAKE_VLLM_READY=0 FAKE_DOCKER_LOGS="INFO Loading safetensors checkpoint shards" \
    "$SPARK" run Qwen/Qwen3-30B --name slow </dev/null 2>&1) || status=$?
  stops=$(cat "${tmp}/stops.log" 2>/dev/null || true)
  [[ "$status" -ne 0 ]] || ok=1
  [[ "$out" == *"did not become ready within 2s"* && "$out" == *"spark logs slow"* ]] || ok=1
  [[ "$out" == *"left running"* && "$out" == *"spark stop slow"* ]] || ok=1
  [[ "$out" != *"backend ready"* && "$out" != *"' started."* ]] || ok=1
  [[ "$stops" != *"stop spark-vllm-slow"* ]] || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

# The success and --no-wait contracts stay as they were: exit 0, with and without the ready mark.
test_startup_success_and_no_wait_exit_zero() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status=0 ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Qwen/Qwen3-30B --name fine </dev/null 2>&1) || status=$?
  [[ "$status" -eq 0 && "$out" == *"waiting for it to serve"* ]] || ok=1
  [[ "$out" == *"Container 'spark-vllm-fine' started. ✓ backend ready"* ]] || ok=1
  status=0
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" FAKE_VLLM_READY=0 FAKE_RESTART_COUNT=5 \
    "$SPARK" run Qwen/Qwen3-30B --name later --port 8011 --no-wait </dev/null 2>&1) || status=$?
  [[ "$status" -eq 0 && "$out" == *"Container 'spark-vllm-later' started."* ]] || ok=1
  [[ "$out" != *"waiting for it to serve"* && "$out" != *"backend ready"* ]] || ok=1
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

# Capturing a run that does not serve would save a launch that reproduces the failure.
test_alias_capture_refuses_unhealthy_run() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin inspect managed out status aliases ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Captured" "$KV_CONFIG"
  aliases="${tmp}/home/.config/spark/aliases.json"
  managed=$'spark-vllm-demo-9b\tOrg/Captured\t8000\t78\t14\t24\tdemo-9b\n'
  inspect=$(jq -nc '[{
    State:{Running:true}, Path:"vllm", Args:["serve","Org/Captured","--gpu-memory-utilization","0.13"],
    Config:{Entrypoint:["vllm","serve"], Cmd:["Org/Captured","--gpu-memory-utilization","0.13"],
      Image:"eugr/spark-vllm:latest", Env:[]},
    Image:("sha256:" + ("a" * 64))
  }]')
  capture() {
    printf '1\n' | env HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 \
      FAKE_MANAGED="$managed" FAKE_CONTAINER_INSPECT_JSON="$inspect" "$@" "$SPARK" alias capture demo 2>&1
  }

  status=0; out=$(capture FAKE_STATE_STATUS=restarting FAKE_RESTART_COUNT=7 FAKE_VLLM_READY=0) || status=$?
  [[ "$status" -ne 0 && "$out" == *"restarting"* && "$out" == *"spark logs demo-9b"* && ! -f "$aliases" ]] || ok=1
  status=0; out=$(capture FAKE_RESTART_COUNT=7 FAKE_VLLM_READY=0) || status=$?
  [[ "$status" -ne 0 && "$out" == *"crash-looping"* && "$out" == *"restarted 7x"* && ! -f "$aliases" ]] || ok=1
  status=0; out=$(capture FAKE_VLLM_READY=0) || status=$?
  [[ "$status" -ne 0 && "$out" == *"not ready"* && ! -f "$aliases" ]] || ok=1
  # A run that crashed once but serves now is healthy, and so is a plain healthy one.
  status=0; out=$(capture FAKE_RESTART_COUNT=1) || status=$?
  [[ "$status" -eq 0 && "$out" == *"Captured 'demo'"* ]] || ok=1
  jq -e '.demo.vllm_args[0:3] == ["vllm","serve","Org/Captured"]' "$aliases" >/dev/null 2>&1 || ok=1
  unset -f capture
  rm -rf "$tmp"
  [[ "$ok" == "0" ]]
}

# A MoE model (vLLM under-profiles these → big startup peak) gets --enforce-eager auto on the first
# launch (no measured peak yet); a dense model does not.
MOE_CONFIG='{ "model_type":"qwen3_moe", "architectures":["Qwen3MoeForCausalLM"],
  "num_hidden_layers":48, "num_key_value_heads":4, "num_attention_heads":32,
  "head_dim":128, "hidden_size":2048, "max_position_embeddings":262144, "num_experts":128,
  "quantization_config":{"quant_method":"nvfp4"}, "num_parameters":30000000000 }'
test_enforce_eager_auto_for_moe() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin moe dense
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Moe" "$MOE_CONFIG"
  make_model "${tmp}/home" "Org/Dense" "$KV_CONFIG"
  moe=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" "$SPARK" run Org/Moe --dry-run </dev/null 2>&1 || true)
  dense=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" "$SPARK" run Org/Dense --dry-run </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$moe" == *"--enforce-eager"* ]] && [[ "$dense" != *"--enforce-eager"* ]]
}

test_hf_moe_nvfp4_emits_marlin_atomic() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Moe" "$MOE_CONFIG"
  meta=$(hf_inspect_json false false null false moe nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Moe --dry-run </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--moe-backend marlin"* ]] && [[ "$out" == *"VLLM_MARLIN_USE_ATOMIC_ADD=1"* ]]
}

test_hf_inspector_compressed_tensors_nvfp4_tag() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  command -v python3 >/dev/null 2>&1 || { printf "skip - python3 not installed\n"; return 0; }
  local tmp q
  tmp=$(mktemp -d)
  make_model "${tmp}/home" "Org/Model-NVFP4" '{ "model_type":"qwen3", "architectures":["Qwen3MoeForCausalLM"],
    "max_position_embeddings":262144, "num_experts":128,
    "quantization_config":{"quant_method":"compressed-tensors"} }'
  q=$(python3 "${ROOT_DIR}/scripts/hf_model_inspect.py" --model-id Org/Model-NVFP4 \
    --local-path "${tmp}/home/.cache/huggingface/hub/models--Org--Model-NVFP4/snapshots/1" \
    | jq -r '.features.quantization')
  rm -rf "$tmp"
  [[ "$q" == "nvfp4" ]]
}

test_hf_inspector_modelopt_hf_quant_nvfp4_tag() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  command -v python3 >/dev/null 2>&1 || { printf "skip - python3 not installed\n"; return 0; }
  local tmp dir q
  tmp=$(mktemp -d)
  make_model "${tmp}/home" "Org/Model-ModelOpt" '{ "model_type":"qwen3", "architectures":["Qwen3MoeForCausalLM"],
    "max_position_embeddings":262144, "num_experts":128,
    "quantization_config":{"quant_method":"modelopt"} }'
  dir="${tmp}/home/.cache/huggingface/hub/models--Org--Model-ModelOpt/snapshots/1"
  printf '%s\n' '{ "quantization": { "quantized_layers": { "layer0": { "quant_algo":"W4A16_NVFP4" } } } }' > "${dir}/hf_quant_config.json"
  q=$(python3 "${ROOT_DIR}/scripts/hf_model_inspect.py" --model-id Org/Model-ModelOpt \
    --local-path "$dir" | jq -r '.features.quantization')
  rm -rf "$tmp"
  [[ "$q" == "nvfp4" ]]
}

test_hf_inspector_prefers_recommended_multiline_command_from_readme() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  command -v python3 >/dev/null 2>&1 || { printf "skip - python3 not installed\n"; return 0; }
  local tmp dir cmd image
  tmp=$(mktemp -d)
  make_model "${tmp}/home" "Org/Model-Readme" '{ "model_type":"qwen3", "architectures":["Qwen3MoeForCausalLM"],
    "max_position_embeddings":262144, "num_experts":128,
    "quantization_config":{"quant_method":"modelopt"} }'
  dir="${tmp}/home/.cache/huggingface/hub/models--Org--Model-Readme/snapshots/1"
  cat > "${dir}/README.md" <<'EOF'
# Test

Use the official `vllm/vllm-openai:nightly` container.

vllm serve Org/Model-Readme --port 8000 --quantization modelopt --max-model-len 262144

For NVIDIA DGX Spark, we recommend using this `vllm serve` command:

```sh
vllm serve Org/Model-Readme \
  --host 0.0.0.0 \
  --port 8000 \
  --trust-remote-code \
  --kv-cache-dtype fp8 \
  --attention-backend flashinfer \
  --moe-backend marlin \
  --max-model-len 262144 \
  --max-num-seqs 4 \
  --max-num-batched-tokens 8192 \
  --enable-chunked-prefill \
  --async-scheduling \
  --enable-prefix-caching \
  --speculative-config '{"method":"mtp","num_speculative_tokens":3,"moe_backend":"triton"}' \
  --load-format fastsafetensors
```
EOF
  cmd=$(python3 -S "${ROOT_DIR}/scripts/hf_model_inspect.py" --model-id Org/Model-Readme \
    --local-path "$dir" --local-files-only | jq -r '.card.recommended_command')
  image=$(python3 -S "${ROOT_DIR}/scripts/hf_model_inspect.py" --model-id Org/Model-Readme \
    --local-path "$dir" --local-files-only | jq -r '.card.recommended_image')
  rm -rf "$tmp"
  [[ "$cmd" == *"--attention-backend flashinfer"* ]] &&
    [[ "$cmd" == *"--speculative-config '{\"method\":\"mtp\",\"num_speculative_tokens\":3,\"moe_backend\":\"triton\"}'"* ]] &&
    [[ "$image" == "vllm/vllm-openai:nightly" ]]
}

test_hf_inspector_tools_requires_tool_calling_signal() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  command -v python3 >/dev/null 2>&1 || { printf "skip - python3 not installed\n"; return 0; }
  local tmp dir generic explicit
  tmp=$(mktemp -d)
  make_model "${tmp}/home" "Org/Model-Tools" '{ "model_type":"qwen3", "architectures":["Qwen3ForCausalLM"],
    "max_position_embeddings":32768 }'
  dir="${tmp}/home/.cache/huggingface/hub/models--Org--Model-Tools/snapshots/1"
  printf '# Test\n\nUseful developer tools and examples.\n' > "${dir}/README.md"
  generic=$(python3 -S "${ROOT_DIR}/scripts/hf_model_inspect.py" --model-id Org/Model-Tools \
    --local-path "$dir" --local-files-only | jq -r '.features.supports_tools')
  printf '# Test\n\nSupports tool calling with <tool_call> blocks.\n' > "${dir}/README.md"
  explicit=$(python3 -S "${ROOT_DIR}/scripts/hf_model_inspect.py" --model-id Org/Model-Tools \
    --local-path "$dir" --local-files-only | jq -r '.features.supports_tools')
  rm -rf "$tmp"
  [[ "$generic" == "false" ]] && [[ "$explicit" == "true" ]]
}

test_qwen35_uses_qwen3_coder_tool_parser() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Qwen35" '{ "model_type":"qwen3_5", "architectures":["Qwen3_5ForConditionalGeneration"], "max_position_embeddings":262144 }'
  meta=$(hf_inspect_json false false 262144 true dense nvfp4 \
    "vllm serve Org/Qwen35 --quantization modelopt" "vllm/vllm-openai:nightly" \
    | jq '.raw.model_type="qwen3_5" | .raw.architectures=["Qwen3_5ForConditionalGeneration"]')
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="vllm/vllm-openai:nightly" \
    "$SPARK" run Org/Qwen35 --dry-run --tools --no-mtp </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--enable-auto-tool-choice --tool-call-parser qwen3_coder"* ]] &&
    [[ "$out" != *"--tool-call-parser qwen3_xml"* ]]
}

test_run_enables_tools_by_default_when_parser_known() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin meta out off forced named ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Tools" "$KV_CONFIG"
  meta=$(hf_inspect_json false false null true)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    "$SPARK" run Org/Tools --dry-run --no-mtp </dev/null 2>&1) || ok=1
  off=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    "$SPARK" run Org/Tools --dry-run --no-mtp --no-tools </dev/null 2>&1) || ok=1
  forced=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    "$SPARK" run Org/Tools --dry-run --no-mtp --tools </dev/null 2>&1) || ok=1
  named=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    "$SPARK" run Org/Tools --dry-run --no-mtp --max-len 16384 </dev/null 2>&1) || ok=1
  rm -rf "$tmp"
  [[ "$out" == *"--enable-auto-tool-choice --tool-call-parser qwen3_xml"* ]] || ok=1
  [[ "$out" == *"--reasoning-parser qwen3"* && "$out" != *"Tool calling off"* ]] || ok=1
  [[ "$off" != *"--enable-auto-tool-choice"* && "$off" != *"--tool-call-parser"* ]] || ok=1
  [[ "$off" == *"--reasoning-parser qwen3"* ]] || ok=1
  [[ "$forced" == *"--enable-auto-tool-choice --tool-call-parser qwen3_xml"* ]] || ok=1
  [[ "$(grep -o -- '--enable-auto-tool-choice' <<<"$out" | wc -l | tr -d ' ')" == "1" ]] || ok=1
  # Tool calling never names the instance.
  [[ "$out" == *"spark.instance=tools "* && "$off" == *"spark.instance=tools "* && "$forced" == *"spark.instance=tools "* ]] || ok=1
  [[ "$named" == *"spark.instance=tools-16k "* && "$named" == *"--enable-auto-tool-choice"* ]] || ok=1
  [[ "$ok" == "0" ]] || printf '%s\n---\n%s\n' "$out" "$off" >&2
  [[ "$ok" == "0" ]]
}

test_run_without_tool_parser_launches_without_tools() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin meta out forced status=0 ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Plain" '{ "model_type":"llama", "architectures":["LlamaForCausalLM"],
    "num_hidden_layers":32, "num_key_value_heads":8, "num_attention_heads":32, "head_dim":128,
    "hidden_size":4096, "max_position_embeddings":32768, "num_parameters":8000000000 }'
  meta=$(hf_inspect_json false false null true | jq -c '.features.family="llama" | .raw.model_type="llama" | .raw.architectures=["LlamaForCausalLM"]')
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    "$SPARK" run Org/Plain --dry-run --no-mtp </dev/null 2>&1) || ok=1
  forced=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    "$SPARK" run Org/Plain --dry-run --no-mtp --tools </dev/null 2>&1) || status=$?
  rm -rf "$tmp"
  [[ "$out" == *"Tool calling off: no tool-call parser known for Org/Plain"* ]] || ok=1
  [[ "$(grep -c '^docker run ' <<<"$out")" == "1" ]] || ok=1
  [[ "$(grep '^docker run ' <<<"$out")" != *"--enable-auto-tool-choice"* ]] || ok=1
  [[ "$status" -ne 0 && "$forced" == *"No tool-call parser known for Org/Plain; cannot use --tools"* ]] || ok=1
  [[ "$forced" != *"Docker command that would be executed"* ]] || ok=1
  [[ "$ok" == "0" ]] || printf '%s\n---\n%s\n' "$out" "$forced" >&2
  [[ "$ok" == "0" ]]
}

test_tools_default_keeps_alias_and_bundle_args() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin aliases meta guided guided_off replay replay_tools clef lookup lookup_off ok=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Model" "$KV_CONFIG"
  make_model "${tmp}/home" "Org/Captured" "$KV_CONFIG"
  make_model "${tmp}/home" alpha-x-ai/clef-flash-NVFP4 "$KV_CONFIG" e676d8e6e14f5ee74830d33fa1fad643d8f53acf
  make_model "${tmp}/home" "sakamakismile/Qwen3.8-27B-MTP-NVFP4" "$KV_CONFIG"
  aliases="${tmp}/home/.config/spark/aliases.json"
  meta=$(hf_inspect_json false false null true)

  # Guided aliases store the default (nothing) unless tool calling is disabled.
  printf 'Org/Model\n\n\n\n\n\n\n\n\n\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_ASSUME_INTERACTIVE=1 "$SPARK" alias create guided >/dev/null 2>&1 || ok=1
  printf 'Org/Model\n\n\n\n\n\n\n\n\ny\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_ASSUME_INTERACTIVE=1 "$SPARK" alias create guided-off >/dev/null 2>&1 || ok=1
  jq -e '.guided.run_args == [] and .["guided-off"].run_args == ["--no-tools"]' "$aliases" >/dev/null || ok=1
  guided=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    "$SPARK" run guided --dry-run </dev/null 2>&1) || ok=1
  guided_off=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    "$SPARK" run guided-off --dry-run </dev/null 2>&1) || ok=1
  [[ "$guided" == *"--enable-auto-tool-choice --tool-call-parser qwen3_xml"* ]] || ok=1
  [[ "$guided_off" == *"Docker command that would be executed"* && "$guided_off" != *"--enable-auto-tool-choice"* ]] || ok=1

  # Captured aliases replay their recorded vLLM arguments unchanged.
  jq '. + {
    replay: {kind:"captured-vllm", backend:"vllm", model:"Org/Captured",
      image:"eugr/spark-vllm:latest", image_id:("sha256:" + ("a" * 64)), vllm_entrypoint:true, env:{},
      vllm_args:["vllm","serve","Org/Captured","--gpu-memory-utilization","0.65","--max-model-len","4096","--port","8000"]},
    "replay-tools": {kind:"captured-vllm", backend:"vllm", model:"Org/Captured",
      image:"eugr/spark-vllm:latest", image_id:("sha256:" + ("a" * 64)), vllm_entrypoint:true, env:{},
      vllm_args:["vllm","serve","Org/Captured","--gpu-memory-utilization","0.65","--max-model-len","4096","--port","8000",
        "--enable-auto-tool-choice","--tool-call-parser","hermes"]}
  }' "$aliases" > "${aliases}.new" && mv "${aliases}.new" "$aliases"
  replay=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 \
    "$SPARK" run replay --dry-run </dev/null 2>&1) || ok=1
  replay_tools=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 \
    "$SPARK" run replay-tools --dry-run </dev/null 2>&1) || ok=1
  [[ "$replay" == *"Docker command that would be executed"* && "$replay" != *"--enable-auto-tool-choice"* ]] || ok=1
  [[ "$replay_tools" == *"--enable-auto-tool-choice --tool-call-parser hermes"* && "$replay_tools" != *"qwen3_xml"* ]] || ok=1

  # Bundles keep their declared vLLM arguments; --no-tools removes tool flags.
  clef=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 \
    "$SPARK" run clef-flash-nvfp4 --dry-run --port 8007 --max-len 4096 </dev/null 2>&1) || ok=1
  lookup=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 \
    "$SPARK" run qwen38-dflash2-lookup --dry-run </dev/null 2>&1) || ok=1
  lookup_off=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 FAKE_DOCKER_IMAGE=nvcr.io/nvidia/vllm:26.04-py3 \
    "$SPARK" run qwen38-dflash2-lookup --dry-run --no-tools </dev/null 2>&1) || ok=1
  rm -rf "$tmp"
  [[ "$clef" == *"Docker command that would be executed"* && "$clef" != *"--enable-auto-tool-choice"* && "$clef" != *"--tool-call-parser"* ]] || ok=1
  [[ "$lookup" == *"--enable-auto-tool-choice --tool-call-parser qwen3_coder"* && "$lookup" != *"qwen3_xml"* ]] || ok=1
  [[ "$(grep -o -- '--enable-auto-tool-choice' <<<"$lookup" | wc -l | tr -d ' ')" == "1" ]] || ok=1
  [[ "$lookup_off" == *"Docker command that would be executed"* ]] || ok=1
  [[ "$lookup_off" != *"--enable-auto-tool-choice"* && "$lookup_off" != *"--tool-call-parser"* ]] || ok=1
  [[ "$ok" == "0" ]]
}

test_gemma4_uses_gemma4_tool_and_reasoning_parsers() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Gemma4" '{ "model_type":"gemma4", "architectures":["Gemma4ForConditionalGeneration"], "max_position_embeddings":262144 }'
  meta=$(hf_inspect_json false true 262144 true moe nvfp4 \
    "vllm serve Org/Gemma4 --quantization modelopt" "vllm/vllm-openai:nightly" \
    | jq '.raw.model_type="gemma4" | .raw.architectures=["Gemma4ForConditionalGeneration"] | .features.is_multimodal=true')
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="vllm/vllm-openai:nightly" \
    "$SPARK" run Org/Gemma4 --dry-run --tools --no-mtp </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--reasoning-parser gemma4"* ]] &&
    [[ "$out" == *"--enable-auto-tool-choice --tool-call-parser gemma4"* ]] &&
    [[ "$out" != *"--attention-backend flashinfer"* ]]
}

test_text_only_uses_vllm_json_multimodal_limit() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Vision" '{ "model_type":"gemma4", "architectures":["Gemma4ForConditionalGeneration"], "max_position_embeddings":262144 }'
  meta=$(hf_inspect_json false true 262144 true moe nvfp4 \
    "vllm serve Org/Vision --quantization modelopt" "vllm/vllm-openai:nightly" \
    | jq '.raw.model_type="gemma4" | .raw.architectures=["Gemma4ForConditionalGeneration"] | .features.is_multimodal=true')
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="vllm/vllm-openai:nightly" \
    "$SPARK" run Org/Vision --dry-run --text-only --no-mtp --max-len 3072 </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *'--limit-mm-per-prompt \{\"image\":0\}'* ]] &&
    [[ "$out" == *"--max-num-batched-tokens 3072"* ]]
}

test_hf_card_context_wins() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Long" "$KV_CONFIG"
  meta=$(hf_inspect_json false false 262144 false dense nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Long --dry-run </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--max-model-len 262144"* ]] && [[ "$out" == *"--max-num-batched-tokens 32768"* ]]
}

test_hf_mtp_auto_enables_when_supported() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin with_mtp without_mtp meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/MTP" "$KV_CONFIG"
  meta=$(hf_inspect_json true false null false dense nvfp4)
  with_mtp=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/MTP --dry-run --explain </dev/null 2>&1 || true)
  rm -f "${tmp}/home/.config/spark/profiles/Org--MTP.json"
  meta=$(hf_inspect_json false false null false dense nvfp4)
  without_mtp=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/MTP --dry-run --explain </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$with_mtp" == *"--speculative-config"* ]] &&
    [[ "$with_mtp" == *"MTP: auto-enable"* ]] &&
    [[ "$without_mtp" != *"--speculative-config"* ]] &&
    [[ "$without_mtp" != *"MTP: auto-enable"* ]]
}

test_run_forwards_unknown_vllm_arguments() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Passthrough" "$KV_CONFIG"
  meta=$(hf_inspect_json false false 32768 false dense nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Passthrough --dry-run --no-mtp \
      --max-num-batched-tokens 12345 --disable-log-stats </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--max-num-batched-tokens 12345 --disable-log-stats"* ]]
}

test_run_forwards_vllm_arguments_after_separator() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/PassthroughSeparator" "$KV_CONFIG"
  meta=$(hf_inspect_json false false 32768 false dense nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/PassthroughSeparator --dry-run --no-mtp -- \
      --future-vllm-flag future-value </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--future-vllm-flag future-value"* ]]
}

test_run_passthrough_speculation_replaces_spark_mtp_default() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta spec count
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/DSpark" "$KV_CONFIG"
  meta=$(hf_inspect_json true false 32768 false dense nvfp4)
  spec='{"method":"dspark","model":"Org/DSpark-Draft","num_speculative_tokens":6}'
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/DSpark --dry-run --speculative-config "$spec" </dev/null 2>&1 || true)
  count=$(grep -o -- '--speculative-config' <<<"$out" | wc -l | tr -d ' ')
  rm -rf "$tmp"
  if [[ "$count" == "1" ]] && [[ "$out" == *"Org/DSpark-Draft"* ]] && [[ "$out" != *'method\":\"mtp'* ]]; then
    return 0
  fi
  printf '%s\n' "$out"
  return 1
}

test_run_accepts_explicit_bfloat16_kv_cache() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/BF16KV" "$KV_CONFIG"
  meta=$(hf_inspect_json false false 32768 false dense nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/BF16KV --dry-run --no-mtp \
      --kv-cache-dtype bfloat16 </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--kv-cache-dtype bfloat16"* ]]
}

test_hf_mtp_raises_memory_floor() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/MTPMem" "$KV_CONFIG"
  meta=$(hf_inspect_json true false 262144 false moe nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/MTPMem --dry-run </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--speculative-config"* ]] &&
    [[ "$out" == *"--gpu-memory-utilization 0.65"* ]]
}

test_hf_stream_interval_from_recommended_command() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Stream" "$KV_CONFIG"
  meta=$(hf_inspect_json true false 262144 false moe nvfp4 \
    "vllm serve Org/Stream --load-format fastsafetensors --stream-interval 32 --speculative-config '{\"method\":\"mtp\",\"num_speculative_tokens\":3,\"moe_backend\":\"triton\"}'")
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    MTP_ENABLED=1 "$SPARK" run Org/Stream --dry-run </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--stream-interval 32"* ]]
}

test_hf_quantization_from_recommended_command() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Quant" "$KV_CONFIG"
  meta=$(hf_inspect_json false false 32768 false dense nvfp4 \
    "vllm serve Org/Quant --quantization modelopt --max-model-len 32768")
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Quant --dry-run --no-mtp </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--quantization modelopt"* ]]
}

test_hf_recommended_official_image_entrypoint() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Official" "$KV_CONFIG"
  meta=$(hf_inspect_json false false 32768 false dense nvfp4 \
    "vllm serve Org/Official --quantization modelopt" "vllm/vllm-openai:nightly")
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    FAKE_DOCKER_IMAGE=$'vllm/vllm-openai:nightly\nnvcr.io/nvidia/vllm:26.05-py3' \
    "$SPARK" run Org/Official --dry-run --no-mtp </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"-e USER=spark -e LOGNAME=spark"* ]] &&
    [[ "$out" == *"vllm/vllm-openai:nightly Org/Official"* ]] &&
    [[ "$out" != *"vllm/vllm-openai:nightly vllm serve"* ]]
}

test_hf_recommended_image_falls_back_to_local_readme() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta model_dir
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/ReadmeImage" "$KV_CONFIG"
  model_dir="${tmp}/home/.cache/huggingface/hub/models--Org--ReadmeImage/snapshots/1"
  printf 'Use docker image `vllm/vllm-openai:nightly`.\n' > "${model_dir}/README.md"
  meta=$(hf_inspect_json false false 32768 false dense nvfp4 \
    "vllm serve Org/ReadmeImage --quantization modelopt")
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    FAKE_DOCKER_IMAGE=$'vllm/vllm-openai:nightly\nnvcr.io/nvidia/vllm:26.05-py3' \
    "$SPARK" run Org/ReadmeImage --dry-run --no-mtp </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"vllm/vllm-openai:nightly Org/ReadmeImage"* ]]
}

test_mtp_batched_tokens_overrides_recommended_command() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/MTPBatch" "$KV_CONFIG"
  meta=$(hf_inspect_json true false 262144 false moe nvfp4 \
    "vllm serve Org/MTPBatch --load-format fastsafetensors --max-num-batched-tokens 8192 --speculative-config '{\"method\":\"mtp\",\"num_speculative_tokens\":3,\"moe_backend\":\"triton\"}'")
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    MTP_ENABLED=1 "$SPARK" run Org/MTPBatch --dry-run </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--max-num-batched-tokens 32768"* ]] &&
    [[ "$out" != *"--max-num-batched-tokens 8192"* ]]
}

test_blackwell_single_stream_mtp_uses_flashinfer_cutlass_and_stream64() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Blackwell" "$MOE_CONFIG"
  meta=$(hf_inspect_json true false 262144 false moe nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_ACCEL=cuda-unified FAKE_NVIDIA_SMI_EXIT=0 FAKE_COMPUTE_CAP=12.1 FAKE_GPU_NAME="NVIDIA GB10" \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    MTP_ENABLED=1 "$SPARK" run Org/Blackwell --dry-run --max-num-seqs 1 </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--stream-interval 64"* ]] &&
    [[ "$out" == *"flashinfer_cutlass"* ]]
}

test_hf_mtp_launch_sets_batched_tokens() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin dargs meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/MTP" "$KV_CONFIG"
  meta=$(hf_inspect_json true true null false dense nvfp4)
  printf 'n\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_ASSUME_INTERACTIVE=1 SPARK_HF_MODEL_INSPECT_JSON="$meta" \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.05-py3" FAKE_DOCKER_ARGS_FILE="${tmp}/d.txt" \
    "$SPARK" run Org/MTP --no-wait >/dev/null 2>&1 || true
  dargs=$(cat "${tmp}/d.txt" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$dargs" == *"--speculative-config"* ]] && [[ "$dargs" == *"--max-num-batched-tokens 32768"* ]]
}

test_hf_kv_fp8_question_and_recommendation() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin ask auto meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/KV" "$KV_CONFIG"
  meta=$(hf_inspect_json false false null false dense nvfp4)
  ask=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/KV --dry-run --explain </dev/null 2>&1 || true)
  rm -f "${tmp}/home/.config/spark/profiles/Org--KV.json"
  meta=$(hf_inspect_json false true null false dense nvfp4)
  auto=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/KV --dry-run --explain </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$ask" == *"KV cache FP8: ask"* ]] &&
    [[ "$auto" == *"KV cache FP8: ask, default no (card recommends)"* ]] &&
    [[ "$auto" != *"--kv-cache-dtype fp8"* ]]
}

test_kv_fp8_override_does_not_persist_to_profile() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out saved
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/KVOverride" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/KVOverride --dry-run --kv-cache-dtype fp8 </dev/null 2>&1 || true)
  saved=$(jq -r '.kv_cache_dtype // ""' "${tmp}/home/.config/spark/profiles/Org--KVOverride.json" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$out" == *"--kv-cache-dtype fp8"* ]] && [[ "$saved" == "auto" ]]
}

test_dry_run_explain_shows_hf_and_flags() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta status=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Explain" "$KV_CONFIG"
  meta=$(hf_inspect_json false false null true dense nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    ALIAS_VLLM_IMAGE_ID="--privileged" ALIAS_VLLM_ENV_JSON='{"EVIL":"1"}' \
    ALIAS_VLLM_ARGS_JSON='["vllm","serve","Evil/Model"]' \
    "$SPARK" run Org/Explain --explain </dev/null 2>&1) || status=$?
  rm -rf "$tmp"
  [[ "$status" == "0" ]] && [[ "$out" == *"Explain"* ]] && [[ "$out" == *"HF:"* ]] && \
    [[ "$out" == *"Features:"* ]] && [[ "$out" == *"vLLM:"* ]] && \
    [[ "$out" == *"--load-format fastsafetensors"* ]] && [[ "$out" == *"Tools:     on (parser qwen3_xml)"* ]] && \
    [[ "$out" == *"--enable-auto-tool-choice --tool-call-parser qwen3_xml"* ]] && \
    [[ "$out" == *"Docker command that would be executed"* ]] && \
    [[ "$out" != *"--privileged"* && "$out" != *"EVIL=1"* && "$out" != *"Evil/Model"* ]]
}

test_hf_metadata_cli_overrides_win() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Override" "$KV_CONFIG"
  meta=$(hf_inspect_json false true 262144 false dense nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Org/Override --dry-run --max-len 4096 --kv-cache-dtype auto </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"--max-model-len 4096"* ]] && [[ "$out" != *"--kv-cache-dtype fp8"* ]]
}

test_calibrate_dry_run_lists_candidates() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out meta
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Calibrate" "$MOE_CONFIG"
  meta=$(hf_inspect_json true false 262144 false moe nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.05-py3" \
    "$SPARK" calibrate Org/Calibrate --dry-run </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Calibration candidates"* ]] &&
    [[ "$out" == *"baseline"* ]] &&
    [[ "$out" == *"mtp-"* ]] &&
    [[ "$out" == *"KV auto"* ]]
}

test_calibrate_saves_best_and_run_uses_it() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out run meta pf saved
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Calibrate" "$MOE_CONFIG"
  meta=$(hf_inspect_json true false 262144 false moe nvfp4)
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    SPARK_HF_MODEL_INSPECT_JSON="$meta" SPARK_CALIBRATE_FAKE_TPS="10 20 30 40 50" \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.05-py3" "$SPARK" calibrate Org/Calibrate --passes 1 --force </dev/null 2>&1 || true)
  pf="${tmp}/home/.config/spark/profiles/Org--Calibrate.json"
  saved=$(jq -r '.calibration.best.tokens_per_second // empty' "$pf" 2>/dev/null || true)
  run=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.05-py3" "$SPARK" run Org/Calibrate --dry-run --explain </dev/null 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Calibration saved: 50"* ]] &&
    [[ "$saved" == "50" ]] &&
    [[ "$run" == *"Calib:"* ]] &&
    [[ "$run" == *"--max-num-seqs 1"* ]] &&
    [[ "$run" == *"--speculative-config"* ]] &&
    [[ "$run" == *"--stream-interval 64"* ]]
}

# Print the first installed locale whose decimal separator is a comma, if any.
comma_decimal_locale() {
  local candidate
  for candidate in es_ES.UTF-8 es_ES.utf8 de_DE.UTF-8 de_DE.utf8 fr_FR.UTF-8 fr_FR.utf8; do
    if [[ "$(LC_ALL="$candidate" bash -c 'printf "%.1f" 1' 2>/dev/null)" == "1,0" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

# Profiles, jq, and awk use a dot decimal separator. Spark must print and parse
# those numbers the same way whatever the host locale is, including LC_ALL.
test_numeric_output_ignores_comma_decimal_locale() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local locale_name tmp fake_bin meta out run status ok=0 var
  locale_name=$(comma_decimal_locale) || { printf "skip - no comma-decimal locale installed\n"; return 0; }
  for var in LANG LC_ALL; do
    tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
    make_model "${tmp}/home" "Org/Calibrate" "$MOE_CONFIG"
    meta=$(hf_inspect_json true false 262144 false moe nvfp4)
    set +e
    out=$(env -u LC_ALL -u LC_NUMERIC "${var}=${locale_name}" \
      HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
      SPARK_HF_MODEL_INSPECT_JSON="$meta" SPARK_CALIBRATE_FAKE_TPS="10.5 20.25 41.22 30.75 12.5" \
      FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.05-py3" "$SPARK" calibrate Org/Calibrate --passes 1 --force </dev/null 2>&1)
    status=$?
    set -e
    [[ "$status" -eq 0 && "$out" == *"41.22 tok/s"* && "$out" != *"41,"* ]] || ok=1
    [[ "$(jq -r '.calibration.best.tokens_per_second // empty' "${tmp}/home/.config/spark/profiles/Org--Calibrate.json" 2>/dev/null)" == "41.22" ]] || ok=1
    set +e
    run=$(env -u LC_ALL -u LC_NUMERIC "${var}=${locale_name}" \
      HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
      FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.05-py3" "$SPARK" run Org/Calibrate --dry-run --explain </dev/null 2>&1)
    status=$?
    set -e
    [[ "$status" -eq 0 && "$run" == *"Calib:     41.22 tok/s"* && "$run" == *"Docker command that would be executed"* ]] || ok=1
    [[ "$run" != *"número no válido"* && "$run" != *"invalid number"* ]] || ok=1
    rm -rf "$tmp"
  done
  [[ "$ok" == "0" ]]
}

# A cached profile from an older spark (no schema_version, missing fields like is_moe) is refreshed
# automatically on the next run — so decisions that depend on the new fields work without user action.
test_profile_schema_autoregen() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out pf sv
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  pf="${tmp}/home/.config/spark/profiles/Qwen--Qwen3-30B.json"
  mkdir -p "$(dirname "$pf")"
  # Stale profile: no schema_version, no is_moe (pre-MoE-detection schema).
  printf '%s\n' '{"model":"Qwen/Qwen3-30B","max_model_len":4096,"gpu_memory_utilization":"0.5","weights_gb":"10","kv_gb":"1","need_gb":"11","kv_cache_dtype":"auto","is_multimodal":false}' > "$pf"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" "$SPARK" run Qwen/Qwen3-30B --dry-run </dev/null 2>&1 || true)
  sv=$(jq -r '.schema_version // "none"' "$pf" 2>/dev/null || echo none)
  rm -rf "$tmp"
  [[ "$out" == *"Refreshing model profile"* ]] && [[ "$sv" == "8" ]]
}

# CUDA-graph calibration over the two-column peak table: eager peak on record + no graph peak →
# calibrate (try graphs); graph peak "oom" → stay eager; numeric graph peak → use graphs. Verified
# via the dry-run launch command (--enforce-eager present or not).
# $3=eager_peak_gb (or ""), $4=cudagraph_peak_gb (number / "oom" / "")
_write_cal_profile() {
  local pf
  pf="$1/.config/spark/profiles/$(printf '%s' "$2" | sed 's,/,--,g').json"
  mkdir -p "$(dirname "$pf")"
  jq -n --arg m "$2" --arg ep "$3" --arg cp "$4" '{
    schema_version:8, model:$m, generated:"2026-01-01", reasoning_parser:"", tool_call_parser:"",
    gpu_memory_utilization:"0.2", max_model_len:8192, is_multimodal:false, is_moe:"1",
    model_size_gb:"10", weights_gb:"10", kv_gb:"1", need_gb:"11", kv_cache_dtype:"auto",
    warmup: {"8192/auto": ({date:"2026-01-01"}
      + (if $ep != "" then {eager_peak_gb: $ep} else {} end)
      + (if $cp != "" then {cudagraph_peak_gb: $cp} else {} end))}
  }' > "$pf"
}
# Legacy single-peak entry (pre-two-column), to verify migration-on-read.
# $3=peak_gb $4=enforce_eager $5=cudagraph_oom
_write_legacy_cal_profile() {
  local pf
  pf="$1/.config/spark/profiles/$(printf '%s' "$2" | sed 's,/,--,g').json"
  mkdir -p "$(dirname "$pf")"
  jq -n --arg m "$2" --arg p "$3" --arg e "$4" --arg c "$5" '{
    schema_version:8, model:$m, generated:"2026-01-01", reasoning_parser:"", tool_call_parser:"",
    gpu_memory_utilization:"0.2", max_model_len:8192, is_multimodal:false, is_moe:"1",
    model_size_gb:"10", weights_gb:"10", kv_gb:"1", need_gb:"11", kv_cache_dtype:"auto",
    warmup: {"8192/auto": {peak_gb:$p, enforce_eager:$e, cudagraph_oom:$c, date:"2026-01-01"}}
  }' > "$pf"
}
_cal_dry() {  # $1=home $2=fake_bin — run dry-run, echo output
  HOME="$1" PATH="$2:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" "$SPARK" run Org/Cal --dry-run </dev/null 2>&1 || true
}
test_cudagraph_calibration() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin cal oom fit
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Cal" "$KV_CONFIG"
  _write_cal_profile "${tmp}/home" "Org/Cal" "15" ""      # eager peak only → calibrate
  cal=$(_cal_dry "${tmp}/home" "$fake_bin")
  _write_cal_profile "${tmp}/home" "Org/Cal" "15" "oom"   # graphs OOMed → stay eager
  oom=$(_cal_dry "${tmp}/home" "$fake_bin")
  _write_cal_profile "${tmp}/home" "Org/Cal" "" "20"      # graphs fit → use graphs
  fit=$(_cal_dry "${tmp}/home" "$fake_bin")
  rm -rf "$tmp"
  local cal_cmd oom_cmd fit_cmd
  cal_cmd=$(printf '%s\n' "$cal" | grep 'vllm serve' || true)
  oom_cmd=$(printf '%s\n' "$oom" | grep 'vllm serve' || true)
  fit_cmd=$(printf '%s\n' "$fit" | grep 'vllm serve' || true)
  [[ "$cal_cmd" != *"--enforce-eager"* ]] && [[ "$cal" == *"Calibrating"* ]] &&
    [[ "$oom_cmd" == *"--enforce-eager"* ]] && [[ "$fit_cmd" != *"--enforce-eager"* ]]
}
test_warmup_legacy_migration() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin cal oom fit
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Org/Cal" "$KV_CONFIG"
  _write_legacy_cal_profile "${tmp}/home" "Org/Cal" "15" "1" "0"   # legacy eager, graphs untried → calibrate
  cal=$(_cal_dry "${tmp}/home" "$fake_bin")
  _write_legacy_cal_profile "${tmp}/home" "Org/Cal" "15" "1" "1"   # legacy eager + cudagraph_oom → eager
  oom=$(_cal_dry "${tmp}/home" "$fake_bin")
  _write_legacy_cal_profile "${tmp}/home" "Org/Cal" "20" "0" "0"   # legacy graphs-worked → use graphs
  fit=$(_cal_dry "${tmp}/home" "$fake_bin")
  rm -rf "$tmp"
  local cal_cmd oom_cmd fit_cmd
  cal_cmd=$(printf '%s\n' "$cal" | grep 'vllm serve' || true)
  oom_cmd=$(printf '%s\n' "$oom" | grep 'vllm serve' || true)
  fit_cmd=$(printf '%s\n' "$fit" | grep 'vllm serve' || true)
  [[ "$cal_cmd" != *"--enforce-eager"* ]] && [[ "$cal" == *"Calibrating"* ]] &&
    [[ "$oom_cmd" == *"--enforce-eager"* ]] && [[ "$fit_cmd" != *"--enforce-eager"* ]]
}

# --- Admission budget (TOTAL − OS reserve) ---
# Admission budget = TOTAL − OS_RESERVE (unified default 7 → 114 GB). 30B need 28 + reserved 90 =
# 118 > 114 → blocked by the budget. Proves the budget binds when stacking models.
test_budget_blocks_when_stacking() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    FAKE_MANAGED='spark-vllm-big\torg/big\t8000\t90.0\t75.0\t15.0\n' \
    "$SPARK" run Qwen/Qwen3-30B --dry-run --max-len 262144 </dev/null 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] && [[ "$out" == *"Not enough memory"* ]] && [[ "$out" == *"OS-reserved"* ]]
}

# The budget applies to a single model too: --mem 0.97 (117.4 GB) exceeds the budget (114) and is
# blocked, suggesting the largest --mem that fits.
test_budget_blocks_single_model() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-unified \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    "$SPARK" run Qwen/Qwen3-30B --mem 0.97 --dry-run </dev/null 2>&1)
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] && [[ "$out" == *"Not enough memory"* ]] && [[ "$out" == *"Available reservation ceiling"* ]]
}

# Discrete GPUs get a smaller OS reserve (2 → budget 119): the full-context stacking case fits.
test_budget_larger_on_discrete() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_model "${tmp}/home" "Qwen/Qwen3-30B" "$KV_CONFIG"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_TOTAL_MEM_GB=121 SPARK_ACCEL=cuda-discrete \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.04-py3" \
    FAKE_MANAGED='spark-vllm-big\torg/big\t8000\t75.0\t60.0\t15.0\n' \
    "$SPARK" run Qwen/Qwen3-30B --dry-run --max-len 262144 </dev/null 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"vllm serve"* ]] && [[ "$out" != *"Not enough memory"* ]]
}

# --- Command coverage: spark's own logic per command (not the external tools) ---
test_pull_vllm_ready() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm "$SPARK" pull Org/Model </dev/null 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Ready. Run: spark run Org/Model"* ]]
}

test_pull_bundle_uses_pinned_revision() {
  local tmp fake_bin out status=0 revision=e676d8e6e14f5ee74830d33fa1fad643d8f53acf
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_HF_ARGS_FILE="$tmp/hf.calls" \
    "$SPARK" pull clef-flash-nvfp4 2>&1) || status=1
  [[ "$(cat "$tmp/hf.calls")" == "download alpha-x-ai/clef-flash-NVFP4 --revision $revision" &&
    -f "$tmp/home/.cache/huggingface/hub/models--alpha-x-ai--clef-flash-NVFP4/snapshots/$revision/model-00001-of-00001.safetensors" &&
    "$out" == *'Ready. Run: spark run clef-flash-nvfp4'* ]] || status=1
  [[ "$status" == 0 ]] || printf '%s\n' "$out" >&2
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_pull_rejects_mutable_or_conflicting_revision() {
  local tmp fake_bin out status=0
  tmp=$(mktemp -d); fake_bin="$tmp/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_HF_ARGS_FILE="$tmp/hf.calls" \
    "$SPARK" pull Org/Model --revision main 2>&1) && status=1
  [[ "$out" == *'immutable commit hash'* && ! -e "$tmp/hf.calls" ]] || status=1
  out=$(HOME="$tmp/home" PATH="$fake_bin:$PATH" FAKE_HF_ARGS_FILE="$tmp/hf.calls" \
    "$SPARK" pull clef-flash-nvfp4 --revision abcdef1 2>&1) && status=1
  [[ "$out" == *"differs from the bundle's pinned revision"* && ! -e "$tmp/hf.calls" ]] || status=1
  rm -rf "$tmp"; [[ "$status" == 0 ]]
}

test_pull_ollama_routes() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama "$SPARK" pull qwen3:30b </dev/null 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"with Ollama"* ]] && [[ "$out" == *"Ready"* ]]
}

test_list_shows_models() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.cache/huggingface/hub/models--Org--Alpha/snapshots/1"
  mkdir -p "${tmp}/home/.cache/huggingface/hub/models--Org--Beta/snapshots/1"
  : > "${tmp}/home/.cache/huggingface/hub/models--Org--Alpha/snapshots/1/model.safetensors"
  : > "${tmp}/home/.cache/huggingface/hub/models--Org--Beta/snapshots/1/model.safetensors"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" list 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"MODEL"* ]] && [[ "$out" == *"STATUS"* ]] &&
    [[ "$out" == *"Org/Alpha"* ]] && [[ "$out" == *"Org/Beta"* ]] &&
    [[ "$out" == *"complete"* ]]
}

test_list_marks_partial_models() {
  local tmp fake_bin out dir
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  dir="${tmp}/home/.cache/huggingface/hub/models--Org--Partial"
  mkdir -p "${dir}/snapshots/1" "${dir}/blobs"
  : > "${dir}/snapshots/1/config.json"
  : > "${dir}/blobs/weights.incomplete"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" list 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Org/Partial"* ]] && [[ "$out" == *"partial"* ]]
}

test_list_ignores_stale_incomplete_blobs() {
  local tmp fake_bin out dir
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  dir="${tmp}/home/.cache/huggingface/hub/models--Org--Complete"
  mkdir -p "${dir}/snapshots/1" "${dir}/blobs"
  : > "${dir}/snapshots/1/config.json"
  : > "${dir}/snapshots/1/model.safetensors"
  : > "${dir}/blobs/old-download.incomplete"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" list 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Org/Complete"* ]] && [[ "$out" == *"complete"* ]] && [[ "$out" != *"partial"* ]]
}

test_list_empty() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" list 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"No models downloaded"* ]]
}

test_rm_removes_the_right_dir() {
  local tmp fake_bin out d
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  d="${tmp}/home/.cache/huggingface/hub/models--Org--Gone"; mkdir -p "${d}/snapshots/1"
  out=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 "$SPARK" rm Org/Gone 2>&1)
  local gone=1; [[ -d "$d" ]] && gone=0
  rm -rf "$tmp"
  [[ "$out" == *"Removed Org/Gone"* ]] && [[ "$gone" -eq 1 ]]
}

test_rm_removes_multiple_models() {
  local tmp fake_bin out a b
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  a="${tmp}/home/.cache/huggingface/hub/models--Org--A"; mkdir -p "${a}/snapshots/1"
  b="${tmp}/home/.cache/huggingface/hub/models--Org--B"; mkdir -p "${b}/snapshots/1"
  out=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 "$SPARK" rm Org/A Org/B 2>&1)
  local gone=1; { [[ -d "$a" ]] || [[ -d "$b" ]]; } && gone=0
  rm -rf "$tmp"
  [[ "$out" == *"Remove 2 models"* ]] && [[ "$out" == *"Removed Org/A"* ]] && [[ "$out" == *"Removed Org/B"* ]] && [[ "$gone" -eq 1 ]]
}

test_rm_missing_model_deletes_none() {
  local tmp fake_bin out a status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  a="${tmp}/home/.cache/huggingface/hub/models--Org--A"; mkdir -p "${a}/snapshots/1"
  out=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 "$SPARK" rm Org/A Org/Missing 2>&1) && status=0 || status=$?
  local still_exists=0; [[ -d "$a" ]] && still_exists=1
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] && [[ "$out" == *"Model 'Org/Missing' not found"* ]] && [[ "$out" != *"Removed Org/A"* ]] && [[ "$still_exists" -eq 1 ]]
}

test_rm_reports_delete_failure() {
  local tmp fake_bin out d hub status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  hub="${tmp}/home/.cache/huggingface/hub"
  d="${hub}/models--Org--Stuck"; mkdir -p "${d}/snapshots/1"
  chmod a-w "$hub"
  out=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_ASSUME_INTERACTIVE=1 "$SPARK" rm Org/Stuck 2>&1) && status=0 || status=$?
  chmod u+w "$hub"
  local still_exists=0; [[ -d "$d" ]] && still_exists=1
  rm -rf "$tmp"
  [[ "$status" -ne 0 ]] && [[ "$out" == *"Failed to remove Org/Stuck"* ]] && [[ "$out" != *"Removed Org/Stuck"* ]] && [[ "$still_exists" -eq 1 ]]
}

test_rm_not_found() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" rm Org/Missing </dev/null 2>&1) || true
  rm -rf "$tmp"
  [[ "$out" == *"not found in cache"* ]]
}

test_logs_ollama_message() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama "$SPARK" logs 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"shared service"* ]] && [[ "$out" == *"journalctl"* ]]
}

test_logs_vllm_no_container() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm "$SPARK" logs Org/Model </dev/null 2>&1) || true
  rm -rf "$tmp"
  [[ "$out" == *"No running instance matches 'Org/Model'"* ]]
}

test_config_set_and_show() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin set_out show_out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  set_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" config --auto-update on 2>&1)
  show_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" config --show 2>&1)
  rm -rf "$tmp"
  [[ "$set_out" == *"Auto-update enabled"* ]] && [[ "$show_out" == *"auto-update: true"* ]]
}

test_config_sets_hermes_context() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out settings max_out show_out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" config --hermes-ctx 131072 2>&1)
  settings=$(cat "${tmp}/home/.config/spark/hermes.json" 2>/dev/null || true)
  max_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" config --hermes-ctx max 2>&1)
  show_out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" config --show 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Hermes context: custom (131072)"* ]] &&
    [[ "$settings" == *'"mode": "custom"'* ]] &&
    [[ "$settings" == *'"length": 131072'* ]] &&
    [[ "$max_out" == *"Hermes context: max (vLLM effective context)"* ]] &&
    [[ "$show_out" == *"hermes-context: max (vLLM effective context)"* ]] &&
    [[ "$show_out" != *"hermes-context: max (min("* ]]
}

test_hermes_context_modes_follow_vllm_limit() {
  local tmp fake_bin max_ctx custom_ctx status=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  max_ctx=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_MANAGED=$'spark-vllm-model\tOrg/Model\t8000\t1\t1\t0\n' \
    FAKE_DOCKER_MAX_MODEL_LEN=262144 \
    bash -c 'source "$1"; workspace_set_env_key HERMES_CONTEXT_MODE max; workspace_hermes_context_for_model Org/Model' _ "$SPARK")
  custom_ctx=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_MANAGED=$'spark-vllm-model\tOrg/Model\t8000\t1\t1\t0\n' \
    FAKE_DOCKER_MAX_MODEL_LEN=32768 \
    bash -c 'source "$1"; workspace_hermes_context_for_model Org/Model' _ "$SPARK")
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_MANAGED=$'spark-vllm-model\tOrg/Model\t8000\t1\t1\t0\n' \
    FAKE_DOCKER_MAX_MODEL_LEN=65536 \
    bash -c 'source "$1"; workspace_set_env_key HERMES_CONTEXT_MODE custom; workspace_set_env_key HERMES_CONTEXT_LENGTH 131072; workspace_hermes_context_for_model Org/Model' _ "$SPARK" >/dev/null 2>&1 || status=$?
  rm -rf "$tmp"
  [[ "$max_ctx" == "262144" ]] && [[ "$custom_ctx" == "32768" ]] && [[ "$status" -ne 0 ]]
}

test_hermes_web_provider_is_ddgs() {
  local tmp fake_bin calls policy wrong=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_NEMOHERMES_FILE="${tmp}/nemo.log" FAKE_HERMES_DDGS_IMPORT_EXIT=1 \
    FAKE_HERMES_DDGS_INSTALL_MARKER="${tmp}/ddgs-installed" \
    FAKE_OPENSHELL_POLICY_BODY_FILE="${tmp}/policy.json" \
    bash -c 'source "$1"; workspace_configure_hermes_web' _ "$SPARK"
  calls=$(cat "${tmp}/nemo.log" 2>/dev/null || true)
  policy=$(cat "${tmp}/policy.json" 2>/dev/null || true)
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_HERMES_STRICT_CONFIG=1 \
    FAKE_OPENSHELL_POLICY_BODY_FILE="${tmp}/policy.json" \
    FAKE_HERMES_PLUGINS_LIST='enabled user 1.0.0 web-spark-ddgs' \
    FAKE_HERMES_WEB_CONFIG_BACKEND=ddgs FAKE_HERMES_WEB_CONFIG_SEARCH=ddgs \
    bash -c 'source "$1"; workspace_hermes_web_ready' _ "$SPARK" || wrong=$?
  rm -rf "$tmp"
  [[ "$calls" == *"uv pip install --link-mode copy --target /sandbox/.hermes/plugins/web-spark-ddgs/vendor --upgrade ddgs==9.15.0"* ]] &&
    [[ "$calls" == *"/sandbox/.hermes/plugins/web-spark-ddgs"* ]] &&
    [[ "$calls" == *"plugin.yaml"* ]] &&
    [[ "$calls" == *"hermes config set --config-accept-new-path --key plugins.enabled --value"*"web-spark-ddgs"* ]] &&
    [[ "$calls" == *"hermes config set --config-accept-new-path --key web.backend --value ddgs"* ]] &&
    [[ "$calls" == *"hermes config set --config-accept-new-path --key web.search_backend --value ddgs"* ]] &&
    ! grep -q 'hermes exec.*hermes config set' <<< "$calls" &&
    [[ "$calls" == *'backend="duckduckgo"'* ]] &&
    [[ "$policy" == *'"/var/tmp"'* ]] &&
    [[ "$policy" == *'"html.duckduckgo.com"'* ]] &&
    [[ "$policy" == *'"pypi.org"'* ]] &&
    [[ "$policy" == *'"files.pythonhosted.org"'* ]] &&
    [[ "$wrong" -eq 0 ]]
}

test_hermes_session_delete_probe_is_rollback_safe() {
  local tmp fake_bin calls failed=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_NEMOHERMES_FILE="${tmp}/nemo.log" \
    bash -c 'source "$1"; workspace_hermes_session_delete_ready' _ "$SPARK"
  calls=$(cat "${tmp}/nemo.log" 2>/dev/null || true)
  HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_HERMES_SESSION_DELETE_EXIT=1 \
    bash -c 'source "$1"; workspace_hermes_session_delete_ready' _ "$SPARK" >/dev/null 2>&1 || failed=$?
  rm -rf "$tmp"
  [[ "$calls" == *"spark-doctor-delete-probe"* ]] &&
    [[ "$calls" == *"rollback"* ]] &&
    [[ "$failed" -ne 0 ]]
}

test_update_accepts_zero_padded_august_month() {
  command -v python3 >/dev/null 2>&1 || { printf "skip - python3 not installed\n"; return 0; }
  local tmp fake_bin out status
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  cat > "${fake_bin}/date" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  +%Y-%m-%d) printf '2026-08-05\n' ;;
  +%y) printf '26\n' ;;
  +%m) printf '08\n' ;;
  *) command /bin/date "$@" ;;
esac
EOF
  chmod +x "${fake_bin}/date"
  set +e
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:26.07-py3" \
    python3 - "$SPARK" <<'PY'
import errno
import os
import pty
import subprocess
import sys

master, slave = pty.openpty()
process = subprocess.Popen(
    [sys.argv[1], "help"],
    stdin=subprocess.DEVNULL,
    stdout=slave,
    stderr=slave,
    env=os.environ,
)
os.close(slave)
chunks = []
while True:
    try:
        data = os.read(master, 4096)
        if not data:
            break
        chunks.append(data)
    except OSError as exc:
        if exc.errno == errno.EIO:
            break
        raise
os.close(master)
sys.stdout.buffer.write(b"".join(chunks))
raise SystemExit(process.wait())
PY
  )
  status=$?
  set -e
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] && [[ "$out" != *"octal"* ]] && [[ "$out" != *"número octal"* ]]
}

test_update_prompts_workspace_tool_updates_one_by_one() {
  local tmp fake_bin out current_tag compose_log nemo_log
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  current_tag="$(date +%y.%m)-py3"
  mkdir -p "${tmp}/home/.config/spark/workspace"
  cat > "${tmp}/home/.config/spark/workspace/secrets.env" <<ENV
WORKSPACE_POSTGRES_IMAGE=postgres:17
WORKSPACE_VIKUNJA_IMAGE=vikunja/vikunja:latest
WORKSPACE_N8N_IMAGE=docker.n8n.io/n8nio/n8n:latest
HERMES_MODEL=main
HERMES_CONTEXT_LENGTH=65536
HERMES_MAX_TOKENS=512
HERMES_REASONING_EFFORT=none
HERMES_LITELLM_BASE_URL=http://127.0.0.1:4000/v1
HERMES_DASHBOARD_PORT=18789
HERMES_POLICY_TIER=restricted
HERMES_URL=https://hermes.test-tailnet.ts.net
ENV
  printf '%s\n' '{"enabled":true,"port":4000,"main":{"provider":"vllm","model":"Org/Alpha"},"providers":{"vllm":{"enabled":true,"port":8000}}}' > "${tmp}/home/.config/spark/gateway.json"
  : > "${tmp}/home/.config/spark/workspace/docker-compose.yml"
  cp "${fake_bin}/curl" "${fake_bin}/curl-runtime"
  cat > "${fake_bin}/curl" <<EOF
#!/usr/bin/env bash
case "\$*" in
  */v1/*|*/key/*|*/user/*) exec "${fake_bin}/curl-runtime" "\$@" ;;
esac
printf 'VERSION="%s"\\n' "$SPARK_VERSION"
EOF
  chmod +x "${fake_bin}/curl"
  out=$(printf 'y\ny\ny\ny\ny\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:${current_tag}" \
    FAKE_COMPOSE_FILE="${tmp}/compose.log" \
    FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.0.55\nLatest maintained version: 0.0.78\nUpdate available:         yes' \
    "$SPARK" update 2>&1)
  compose_log=$(cat "${tmp}/compose.log" 2>/dev/null || echo "")
  nemo_log=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$out" == *"Available update actions:"* ]] &&
    [[ "$out" == *"Postgres image: postgres:17"* ]] &&
    [[ "$out" == *"Vikunja image: vikunja/vikunja:latest"* ]] &&
    [[ "$out" == *"n8n image: docker.n8n.io/n8nio/n8n:latest"* ]] &&
    [[ "$out" == *"NemoHermes:"* ]] &&
    [[ "$out" != *"Tailscale self-update check"* ]] &&
    [[ "$compose_log" == *"pull postgres"* ]] &&
    [[ "$compose_log" == *"pull vikunja"* ]] &&
    [[ "$compose_log" == *"pull n8n"* ]] &&
    [[ "$compose_log" == *"up -d --remove-orphans"* ]] &&
    [[ "$nemo_log" == *"hermes rebuild"* ]] &&
    [[ "$nemo_log" == *"NEMOCLAW_ENDPOINT_URL=http://host.openshell.internal:4000/v1"* ]] &&
    [[ "$nemo_log" == *"NEMOCLAW_MODEL=main"* ]] &&
    [[ "$nemo_log" == *"NEMOCLAW_NO_GPU=1"* ]] &&
    [[ "$nemo_log" == *"NEMOCLAW_SANDBOX_GPU=0"* ]] &&
    [[ "$nemo_log" == *"COMPATIBLE_API_KEY=sk-"* ]]
}

test_update_skips_images_already_at_remote_digest() {
  local tmp fake_bin out compose_log digest
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  digest="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  mkdir -p "${tmp}/home/.config/spark/workspace"
  printf '%s\n' \
    'WORKSPACE_TASK_MANAGER=vikunja' \
    'WORKSPACE_POSTGRES_IMAGE=postgres:18' \
    'WORKSPACE_VIKUNJA_IMAGE=vikunja/vikunja:latest' \
    'WORKSPACE_N8N_IMAGE=docker.n8n.io/n8nio/n8n:latest' \
    > "${tmp}/home/.config/spark/workspace/secrets.env"
  : > "${tmp}/home/.config/spark/workspace/docker-compose.yml"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_DOCKER_LOCAL_DIGEST="$digest" FAKE_DOCKER_REMOTE_DIGEST="$digest" \
    FAKE_COMPOSE_FILE="${tmp}/compose.log" "$SPARK" update --postgresql --task-manager --n8n 2>&1)
  compose_log=$(cat "${tmp}/compose.log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$out" == *"Postgres image is up to date"* ]] &&
    [[ "$out" == *"Vikunja image is up to date"* ]] &&
    [[ "$out" == *"n8n image is up to date"* ]] &&
    [[ "$out" == *$'Available update actions:\n    none'* ]] &&
    [[ "$compose_log" != *"pull"* ]]
}

test_update_parses_human_buildx_digest_output() {
  local tmp fake_bin out digest remote_output
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  digest="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  remote_output=$'Name: docker.io/library/postgres:17\nMediaType: application/vnd.oci.image.index.v1+json\nDigest: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
  mkdir -p "${tmp}/home/.config/spark/workspace"
  printf '%s\n' \
    'WORKSPACE_TASK_MANAGER=todoist' \
    'WORKSPACE_POSTGRES_IMAGE=postgres:17' \
    > "${tmp}/home/.config/spark/workspace/secrets.env"
  : > "${tmp}/home/.config/spark/workspace/docker-compose.yml"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_DOCKER_LOCAL_DIGEST="$digest" FAKE_DOCKER_REMOTE_OUTPUT="$remote_output" \
    "$SPARK" update --postgresql 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Postgres image is up to date (postgres:17)"* ]] &&
    [[ "$out" != *"Could not check latest Postgres image"* ]]
}

test_update_uses_supported_nemohermes_check_command() {
  local tmp fake_bin out nemo_log
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  nemo_log="${tmp}/nemohermes.log"
  out=$(printf 'n\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_NEMOHERMES_FILE="$nemo_log" \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.0.55\nLatest maintained version: 0.0.78\nUpdate available:         yes' \
    "$SPARK" update --nemohermes 2>&1)
  [[ -n "$out" ]]
  grep -qx 'update --check' "$nemo_log"
  local status=$?
  rm -rf "$tmp"
  return "$status"
}

test_update_checks_active_super_productivity_release() {
  local tmp fake_bin out curl_log
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  curl_log="${tmp}/curl.log"
  mkdir -p "${tmp}/home/.config/spark/workspace"
  printf '%s\n' \
    'WORKSPACE_TASK_MANAGER=super-productivity' \
    'WORKSPACE_SUPER_PRODUCTIVITY_VERSION=v18.15.1' \
    'WORKSPACE_SUPERSYNC_IMAGE=spark/supersync:18.15.1' \
    > "${tmp}/home/.config/spark/workspace/secrets.env"
  : > "${tmp}/home/.config/spark/workspace/docker-compose.yml"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$FAKE_CURL_FILE"\nprintf '\''{"tag_name":"v18.16.0"}\\n'\''\n' > "${fake_bin}/curl"
  chmod +x "${fake_bin}/curl"
  out=$(printf 'n\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_CURL_FILE="$curl_log" \
    "$SPARK" update --task-manager 2>&1)
  [[ "$out" == *"Super Productivity: v18.15.1 → v18.16.0"* ]] &&
    grep -q 'super-productivity/super-productivity/releases/latest' "$curl_log"
  local status=$?
  rm -rf "$tmp"
  return "$status"
}

test_update_rebuilds_active_super_productivity_release() {
  local tmp log status calls
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/home/.config/spark/workspace"
  printf '%s\n' \
    'HERMES_MODEL=Org/Alpha' \
    'N8N_OWNER_FIRST_NAME=massimo' \
    'SUPER_PRODUCTIVITY_USER_EMAIL=m@example.com' \
    'N8N_BASIC_AUTH_USER=m@example.com' \
    > "${tmp}/home/.config/spark/workspace/secrets.env"
  log="${tmp}/calls"
  HOME="${tmp}/home" SPARK_OS_OVERRIDE=Linux SPARK_ARCH_OVERRIDE=aarch64 \
    SPARK_ACCEL=cpu SPARK_BACKEND=ollama SPARK_TEST_LOG="$log" bash -c '
      source "$1"
      workspace_setup() {
        printf "version=%s\nsync=%s\nelectron=%s\nargs=%s\n" \
          "$SPARK_WORKSPACE_SUPER_PRODUCTIVITY_VERSION" \
          "$SPARK_WORKSPACE_SUPERSYNC_IMAGE" \
          "$SPARK_WORKSPACE_SUPER_PRODUCTIVITY_ELECTRON_IMAGE" "$*" \
          > "$SPARK_TEST_LOG"
      }
      workspace_update_super_productivity_release v18.16.0
    ' _ "$SPARK"
  status=$?
  calls=$(cat "$log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$status" -eq 0 ]] &&
    [[ "$calls" == *"version=v18.16.0"* ]] &&
    [[ "$calls" == *"sync=spark/supersync:18.16.0"* ]] &&
    [[ "$calls" == *"electron=spark/super-productivity-electron:18.16.0"* ]] &&
    [[ "$calls" == *"args=--yes --task-manager super-productivity --model Org/Alpha"* ]]
}

test_update_flags_limit_checks_and_actions() {
  local tmp fake_bin out compose_log old_digest new_digest
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  old_digest="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  new_digest="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  mkdir -p "${tmp}/home/.config/spark/workspace"
  printf '%s\n' \
    'WORKSPACE_TASK_MANAGER=vikunja' \
    'WORKSPACE_POSTGRES_IMAGE=postgres:18' \
    'WORKSPACE_VIKUNJA_IMAGE=vikunja/vikunja:latest' \
    'WORKSPACE_N8N_IMAGE=docker.n8n.io/n8nio/n8n:latest' \
    > "${tmp}/home/.config/spark/workspace/secrets.env"
  : > "${tmp}/home/.config/spark/workspace/docker-compose.yml"
  out=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_DOCKER_LOCAL_DIGEST="$old_digest" FAKE_DOCKER_REMOTE_DIGEST="$new_digest" \
    FAKE_COMPOSE_FILE="${tmp}/compose.log" "$SPARK" update --postgresql 2>&1)
  compose_log=$(cat "${tmp}/compose.log" 2>/dev/null || true)
  rm -rf "$tmp"
  [[ "$out" == *"Postgres image: postgres:18"* ]] &&
    [[ "$out" != *"Vikunja image:"* ]] &&
    [[ "$out" != *"n8n image:"* ]] &&
    [[ "$out" != *"NemoHermes"* ]] &&
    [[ "$compose_log" == *"pull postgres"* ]] &&
    [[ "$compose_log" != *"pull vikunja"* ]] &&
    [[ "$compose_log" != *"pull n8n"* ]]
}

test_update_solo_alias_checks_only_spark() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  printf '#!/usr/bin/env bash\nprintf '\''VERSION="99.0.0"\\n'\''\n' > "${fake_bin}/curl"
  chmod +x "${fake_bin}/curl"
  out=$(printf 'n\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" update --solo 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"spark CLI: v${SPARK_VERSION} → v99.0.0"* ]] &&
    [[ "$out" != *"NGC vLLM"* ]] &&
    [[ "$out" != *"Postgres"* ]] &&
    [[ "$out" != *"NemoHermes"* ]]
}

test_update_does_not_suggest_spark_downgrade() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  printf '#!/usr/bin/env bash\nprintf '\''VERSION="0.0.1"\\n'\''\n' > "${fake_bin}/curl"
  chmod +x "${fake_bin}/curl"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" update --spark 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"spark CLI is up to date (v${SPARK_VERSION})"* ]] &&
    [[ "$out" == *$'Available update actions:\n    none'* ]]
}

test_update_nemohermes_failure_explains_rebuild_env() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  cat > "${fake_bin}/curl" <<EOF
#!/usr/bin/env bash
printf 'VERSION="%s"\\n' "$SPARK_VERSION"
EOF
  chmod +x "${fake_bin}/curl"
  out=$(printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:$(date +%y.%m)-py3" \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.0.55\nLatest maintained version: 0.0.78\nUpdate available:         yes' \
    FAKE_NEMOHERMES_EXIT=9 \
    "$SPARK" update 2>&1 || true)
  rm -rf "$tmp"
  [[ "$out" == *"Failed to update NemoHermes sandbox"* ]] &&
    [[ "$out" == *"workspace inference env"* ]] &&
    [[ "$out" == *"external provider"* ]]
}

test_update_nemohermes_rebuild_uses_stored_compatible_key() {
  local tmp fake_bin nemo_log
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark/workspace"
  cat > "${tmp}/home/.config/spark/workspace/secrets.env" <<ENV
HERMES_MODEL=main
HERMES_CONTEXT_LENGTH=65536
HERMES_MAX_TOKENS=512
HERMES_REASONING_EFFORT=none
HERMES_LITELLM_BASE_URL=https://external.example/v1
COMPATIBLE_API_KEY=stored-compatible-key
ENV
  cat > "${fake_bin}/curl" <<EOF
#!/usr/bin/env bash
printf 'VERSION="%s"\\n' "$SPARK_VERSION"
EOF
  chmod +x "${fake_bin}/curl"
  printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:$(date +%y.%m)-py3" \
    FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.0.55\nLatest maintained version: 0.0.78\nUpdate available:         yes' \
    "$SPARK" update >/dev/null 2>&1
  nemo_log=$(cat "${tmp}/nemohermes.log" 2>/dev/null || echo "")
  rm -rf "$tmp"
  [[ "$nemo_log" == *"COMPATIBLE_API_KEY=stored-compatible-key"* ]]
}

# Create a NemoClaw remote whose lkg tag is a commit from the given date, and an
# installed clone whose only commit is from the other date.
make_nemoclaw_clone() {
  local dir="$1" home="$2" maintained_date="$3" installed_date="$4" spec path date
  for spec in "${dir}/nemoclaw|${maintained_date}" "${home}/.nemoclaw/source|${installed_date}"; do
    path="${spec%|*}"; date="${spec#*|}"
    git init -q "$path"
    GIT_AUTHOR_DATE="$date" GIT_COMMITTER_DATE="$date" git -C "$path" \
      -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
      commit -q --allow-empty -m "$path"
  done
  git -C "${dir}/nemoclaw" tag lkg
}

make_nemohermes_workspace_env() {
  mkdir -p "$1/.config/spark/workspace"
  printf '%s\n' HERMES_MODEL=main HERMES_LITELLM_BASE_URL=https://external.example/v1 \
    COMPATIBLE_API_KEY=stored-compatible-key > "$1/.config/spark/workspace/secrets.env"
}

test_update_detects_nemohermes_clone_older_than_maintained_release() {
  local tmp fake_bin out newer unknown
  local check=$'Current NemoHermes version: 0.1.0\nLatest maintained version: 0.0.148\nUpdate available:         no'
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_nemoclaw_clone "$tmp" "${tmp}/home" 2026-12-14T00:00:00Z 2026-08-05T00:00:00Z
  out=$(printf 'n\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_NEMOCLAW_REPO_URL="file://${tmp}/nemoclaw" FAKE_NEMOHERMES_UPDATE_CHECK="$check" \
    "$SPARK" update --nemohermes 2>&1)
  # A release newer than the maintained tag is not an update.
  rm -rf "${tmp}/nemoclaw" "${tmp}/home/.nemoclaw"
  make_nemoclaw_clone "$tmp" "${tmp}/home" 2026-12-14T00:00:00Z 2026-12-22T00:00:00Z
  newer=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_NEMOCLAW_REPO_URL="file://${tmp}/nemoclaw" FAKE_NEMOHERMES_UPDATE_CHECK="$check" \
    "$SPARK" update --nemohermes </dev/null 2>&1)
  # "unknown" contains "no": it must not count as up to date.
  rm -rf "${tmp}/home/.nemoclaw"
  unknown=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.1.0\nLatest maintained version: unknown\nUpdate available:         unknown' \
    "$SPARK" update --nemohermes </dev/null 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"NemoHermes: update available"* ]] &&
    [[ "$newer" == *"NemoHermes is up to date"* ]] &&
    [[ "$unknown" == *"Could not check latest NemoHermes version"* ]]
}

test_update_installs_nemohermes_before_rebuilding_sandbox() {
  local tmp fake_bin calls
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_nemohermes_workspace_env "${tmp}/home"
  make_nemoclaw_clone "$tmp" "${tmp}/home" 2026-12-14T00:00:00Z 2026-08-05T00:00:00Z
  printf '{"sandboxes":{"hermes":{"nemoclawVersion":"0.1.0"}}}\n' > "${tmp}/home/.nemoclaw/sandboxes.json"
  # The installer refuses the maintained release unless it is named explicitly,
  # and rejects executable directories that the group can write.
  mkdir -p "${tmp}/home/.nvm/versions/node/v22.0.0/lib/node_modules" "${tmp}/home/.local/bin"
  chmod -R g+w "${tmp}/home/.nvm" "${tmp}/home/.local"
  mv "${fake_bin}/curl" "${fake_bin}/curl-default"
  cat > "${fake_bin}/curl" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *"https://www.nvidia.com/nemoclaw.sh"* ]] || exec curl-default "$@"
echo '[ -z "$(find "$HOME/.nvm" "$HOME/.local" -type d -perm -020)" ] || exit 1
echo "installer ${NEMOCLAW_AGENT} ${NEMOCLAW_INSTALL_TAG} ${NEMOCLAW_NON_INTERACTIVE} $(umask)" >> "$FAKE_NEMOHERMES_FILE"'
EOF
  chmod +x "${fake_bin}/curl"
  (umask 002; printf 'y\n' | env -u NVM_DIR HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_NEMOCLAW_REPO_URL="file://${tmp}/nemoclaw" FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.1.0\nLatest maintained version: 0.0.148\nUpdate available:         no' \
    FAKE_NEMOHERMES_VERSION='nemohermes v0.0.148' \
    "$SPARK" update --nemohermes >/dev/null 2>&1)
  calls=$(grep -E '^(installer|update --yes|hermes rebuild)' "${tmp}/nemohermes.log" || true)
  rm -rf "$tmp"
  [[ "$calls" == $'installer hermes v0.0.148 1 0022\nhermes rebuild --yes' ]]
}

test_update_stops_when_nemohermes_installer_fails() {
  local tmp fake_bin calls out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_nemohermes_workspace_env "${tmp}/home"
  make_nemoclaw_clone "$tmp" "${tmp}/home" 2026-12-14T00:00:00Z 2026-08-05T00:00:00Z
  printf '{"sandboxes":{"hermes":{"nemoclawVersion":"0.1.0"}}}\n' > "${tmp}/home/.nemoclaw/sandboxes.json"
  mv "${fake_bin}/curl" "${fake_bin}/curl-default"
  # The installer replaces the CLI and then stops at the sandbox backup.
  cat > "${fake_bin}/curl" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *"https://www.nvidia.com/nemoclaw.sh"* ]] || exec curl-default "$@"
echo 'echo installer >> "$FAKE_NEMOHERMES_FILE"
git -C "$HOME/.nemoclaw/source" fetch -q origin lkg && git -C "$HOME/.nemoclaw/source" checkout -q FETCH_HEAD
exit 1'
EOF
  chmod +x "${fake_bin}/curl"
  out=$(printf 'y\n' | env -u NVM_DIR HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    SPARK_NEMOCLAW_REPO_URL="file://${tmp}/nemoclaw" FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_NEMOHERMES_UPDATE_CHECK=$'Current NemoHermes version: 0.1.0\nLatest maintained version: 0.0.148\nUpdate available:         no' \
    FAKE_NEMOHERMES_VERSION='nemohermes v0.0.148' \
    "$SPARK" update --nemohermes 2>&1)
  calls=$(grep -E '^(installer|hermes rebuild)' "${tmp}/nemohermes.log" || true)
  rm -rf "$tmp"
  [[ "$calls" == installer ]] && [[ "$out" == *"Failed to update NemoHermes sandbox"* ]]
}

test_update_starts_hermes_before_nemohermes_or_stops() {
  local out
  out=$(SPARK_WORKSPACE_HERMES_START_ATTEMPTS=1 bash -c '
    source "$1"
    running=0 can_start=1
    workspace_hermes_container_name() { printf "openshell-hermes-1\n"; }
    workspace_hermes_running_container_name() { [[ "$running" == 1 ]]; }
    workspace_refresh_openshell_client_cert() { :; }
    nemohermes() { printf "nemohermes %s\n" "$*" >&2; running="$can_start"; }
    nemohermes_export_workspace_env() { :; }
    workspace_update_nemohermes_if_needed() { printf "update\n"; }
    workspace_hermes_sandbox_current() { :; }
    { nemohermes_update_with_workspace_env && printf "updated\n"; } 2>/dev/null
    running=0 can_start=0
    nemohermes_update_with_workspace_env 2>&1 || printf "stopped\n"
  ' _ "$SPARK")
  [[ "$(grep -cx update <<< "$out")" == 1 ]] && [[ "$out" == *updated* ]] &&
    [[ "$out" == *"spark ws repair --recreate-hermes"* ]] && [[ "$out" == *stopped ]]
}

test_workspace_renews_openshell_client_certificate() {
  local tmp out
  tmp=$(mktemp -d)
  mkdir -p "${tmp}/.config/openshell/gateways/nemoclaw/mtls" "${tmp}/.local/state/nemoclaw/openshell-docker-gateway/tls"
  printf old > "${tmp}/.config/openshell/gateways/nemoclaw/mtls/ca.crt"
  printf new > "${tmp}/.local/state/nemoclaw/openshell-docker-gateway/tls/ca.crt"
  printf '{"gateway_endpoint":"https://127.0.0.1:8080"}\n' > "${tmp}/.config/openshell/gateways/nemoclaw/metadata.json"
  out=$(env -u XDG_STATE_HOME -u XDG_CONFIG_HOME HOME="$tmp" bash -c '
    source "$1"
    registered="$HOME/.config/openshell/gateways/nemoclaw" add_rc=1
    openshell() {
      printf "%s\n" "$*" >> "$HOME/calls"
      case "$2" in
        remove) rm -r "$registered" ;;
        add) [[ "$add_rc" == 0 ]] || return 1
          mkdir -p "$registered/mtls"; cp "$OPENSHELL_LOCAL_TLS_DIR/ca.crt" "$registered/mtls/" ;;
      esac
    }
    # A failed registration must not lose the previous one.
    workspace_refresh_openshell_client_cert >/dev/null 2>&1 || cat "$registered/mtls/ca.crt"
    add_rc=0
    workspace_refresh_openshell_client_cert >/dev/null 2>&1 && cat "$registered/mtls/ca.crt"
    : > "$HOME/calls"
    workspace_refresh_openshell_client_cert && [[ ! -s "$HOME/calls" ]] && printf " unchanged"
  ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$out" == "oldnew unchanged" ]]
}

make_hermes_backup() {
  local dir="$1/.nemoclaw/rebuild-backups/hermes/2026-12-29T09-24-59-865Z"
  mkdir -p "${dir}/runtime" "${dir}/skills/mine" "${dir}/plugins/nemoclaw" "${dir}/plugins/own" "${dir}/logs"
  printf '{"version":1,"sandboxName":"hermes","dir":"/sandbox/.hermes","failedBackupDirs":[]}\n' > "${dir}/rebuild-manifest.json"
  printf 'soul\n' > "${dir}/SOUL.md"; printf 'mine\n' > "${dir}/skills/mine/SKILL.md"
  printf 'old\n' > "${dir}/plugins/nemoclaw/plugin.yaml"; printf 'own\n' > "${dir}/plugins/own/plugin.yaml"
  python3 -I -c '
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("create table sessions (id text)")
db.executemany("insert into sessions values (?)", [("a",), ("b",)])
db.commit()
' "${dir}/runtime/state.db"
  printf '%s\n' "$dir"
}

test_workspace_recreate_hermes_checks_the_backup() {
  local tmp dir out
  tmp=$(mktemp -d); dir=$(make_hermes_backup "$tmp")
  out=$(HOME="$tmp" bash -c '
    source "$1"
    stopped_at=2026-12-29T09:25:15.52326264Z running=1
    docker() { printf "%s\n" "$stopped_at"; }
    workspace_hermes_running_container_name() { return "$running"; }
    check() { workspace_hermes_recreate_backup "$@" >/dev/null 2>&1 && printf "ok " || printf "refused "; }
    check old-container
    stopped_at=2026-12-29T10:25:15Z; check old-container
    stopped_at=2026-12-29T09:25:15Z running=0; check old-container
    running=1
    printf broken > "$2/kanban.db"; check old-container; rm "$2/kanban.db"
    sed -i.bak "s/\\[\\]/[\"skills\"]/" "$2/rebuild-manifest.json"; check old-container
    rm -r "$2"; check ""
  ' _ "$SPARK" "$dir")
  rm -rf "$tmp"
  [[ "$out" == "ok refused refused refused refused refused " ]] || { printf '%s\n' "$out"; return 1; }
}

test_workspace_recreate_hermes_saves_before_removing_and_resumes() {
  local tmp out expected
  tmp=$(mktemp -d); make_hermes_backup "$tmp" >/dev/null
  mkdir -p "${tmp}/.config/spark/workspace" "${tmp}/.local/state/nemoclaw/openshell-docker-gateway"
  printf '{"sandboxes":{"hermes":{}}}\n' > "${tmp}/.nemoclaw/sandboxes.json"
  printf old > "${tmp}/.local/state/nemoclaw/openshell-docker-gateway/openshell.db"
  out=$(env -u XDG_STATE_HOME -u XDG_CONFIG_HOME -u XDG_DATA_HOME HOME="$tmp" bash -c '
    source "$1"
    current_container=openshell-hermes-1 onboard_rc=1 restore_rc=1 commit_rc=1
    WORKSPACE_CONFIG_DIR="$HOME/.config/spark/workspace" WORKSPACE_DATA_DIR="$HOME/data"
    note() { printf "%s\n" "$*" >> "$HOME/calls"; }
    workspace_hermes_container_name() { printf "%s\n" "$current_container"; }
    workspace_hermes_running_container_name() { [[ "$current_container" == new ]]; }
    workspace_hermes_sandbox_current() { [[ "$current_container" == new ]]; }
    workspace_refresh_openshell_client_cert() { :; }
    systemctl() { return 1; }
    docker() { case "$*" in
      *sandbox-workspace*) printf "default\n" ;;
      inspect*) printf "2026-12-29T09:25:15Z\n" ;;
      commit*) note "commit $2"; return "$commit_rc" ;;
    esac; }
    nemohermes_export_workspace_env() { export NEMOCLAW_DASHBOARD_PORT=18789; }
    workspace_secure_nemoclaw_dirs() { :; }
    nemohermes() { case "$*" in
      *destroy*) note "$*"; current_container=""; printf "{\"sandboxes\":{}}\n" > "$HOME/.nemoclaw/sandboxes.json" ;;
      onboard*) note onboard; return "$onboard_rc" ;;
      *"--key sessions.auto_prune --value false") note "keep old chats" ;;
    esac; }
    workspace_restore_hermes_state() { note "restore ${1##*/}"; return "$restore_rc"; }
    workspace_set_env_key() { :; }
    workspace_configure_hermes_web() { note web; return 1; }
    step() { note "-"; if workspace_recreate_hermes >/dev/null 2>&1; then note "rc 0"; else note "rc 1"; fi; }
    step
    commit_rc=0; step
    [[ -f "$(echo "$HOME"/data/backups/hermes-recreate-*/openshell.db)" ]] && note "database kept"
    printf new > "$HOME/.local/state/nemoclaw/openshell-docker-gateway/openshell.db"
    onboard_rc=0; step
    current_container=new; restore_rc=0; step
    [[ ! -e "$WORKSPACE_CONFIG_DIR/hermes-restore-pending" ]] && note "finished"
    [[ "$(cat "$HOME/.local/state/nemoclaw/openshell-docker-gateway/openshell.db")" == new ]] && note "new database"
    printf "{\"sandboxes\":{\"hermes\":{},\"other\":{}}}\n" > "$HOME/.nemoclaw/sandboxes.json"
    step
    cat "$HOME/calls"
  ' _ "$SPARK")
  rm -rf "$tmp"
  expected=$'-\ncommit openshell-hermes-1\nrc 1
-\ncommit openshell-hermes-1\nhermes destroy --yes --cleanup-gateway\nonboard\nrc 1\ndatabase kept
-\nonboard\nkeep old chats\nrestore 2026-12-29T09-24-59-865Z\nrc 1
-\nkeep old chats\nrestore 2026-12-29T09-24-59-865Z\nweb\nrc 0\nfinished\nnew database
-\nrc 1'
  [[ "$out" == "$expected" ]] || { printf '%s\n' "$out"; return 1; }
}

test_workspace_recreate_hermes_deletes_unlabeled_sandbox_by_id() {
  local out
  out=$(bash -c '
    source "$1"
    label="" sandboxes="[{\"name\":\"hermes\",\"id\":\"id-1\"}]" present=1
    docker() {
      [[ "$present" == 1 ]] || return 1
      case "$*" in
        *sandbox-workspace*) printf "%s\n" "$label" ;;
        *sandbox-id*) printf "id-1\n" ;;
      esac
    }
    openshell() { case "$2" in
      list) printf "%s\n" "$sandboxes" ;;
      delete) present=0; printf "deleted " ;;
    esac; }
    check() { workspace_delete_unlabeled_hermes_sandbox old && printf "ok " || printf "refused "; }
    check
    present=1 label=default; check
    label="" sandboxes="[{\"name\":\"hermes\",\"id\":\"id-2\"}]"; check
    sandboxes="[]"; check
  ' _ "$SPARK")
  [[ "$out" == "deleted ok ok refused refused " ]] || { printf '%s\n' "$out"; return 1; }
}

test_workspace_finds_hermes_container_of_new_openshell() {
  local out
  out=$(bash -c '
    source "$1"
    docker() { printf "%s\n" "$names"; }
    for names in openshell-default--hermes-a3a45115 openshell-hermes-267c2b30 workspace-hermes \
      spark-hermes-dashboard-proxy; do
      workspace_hermes_container_name || printf "none\n"
    done
  ' _ "$SPARK")
  [[ "$out" == $'openshell-default--hermes-a3a45115\nopenshell-hermes-267c2b30\nworkspace-hermes\nnone' ]]
}

test_workspace_accepts_tailscale_services_hosted_here() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local out
  out=$(bash -c '
    source "$1"
    json="{\"Self\":{\"CapMap\":{\"service-host\":[{\"svc:n8n\":[\"100.64.0.8\",\"fd7a::8\"],\"svc:hermes\":[\"100.64.0.9\"]}]}}}"
    workspace_tailscale_status_json() { printf "%s\n" "$json"; }
    workspace_task_manager_hosted() { return 1; }
    printf "missing=[%s]\n" "$(workspace_tailscale_missing_services "$json")"
    curl() { [[ "$*" == *"--resolve hermes.example.ts.net:443:100.64.0.9 "* && "$*" != *" -k"* ]]; }
    workspace_http_ready https://hermes.example.ts.net/ && printf "hosted\n"
    workspace_http_ready https://other.example.ts.net/ || printf "not hosted\n"
    workspace_http_ready http://127.0.0.1:1/ || printf "local\n"
  ' _ "$SPARK")
  [[ "$out" == $'missing=[]\nhosted\nnot hosted\nlocal' ]] || { printf '%s\n' "$out"; return 1; }
}

test_workspace_start_keeps_urls_when_tailscale_check_fails() {
  local tmp out
  tmp=$(mktemp -d); mkdir -p "${tmp}/.config/spark/workspace"
  printf '%s\n' HERMES_URL=https://hermes.example.ts.net N8N_URL=https://n8n.example.ts.net \
    WORKSPACE_TAILSCALE_MODE=services > "${tmp}/.config/spark/workspace/secrets.env"
  chmod 600 "${tmp}/.config/spark/workspace/secrets.env"
  out=$(HOME="$tmp" SPARK_WORKSPACE_MODEL_SERVER_READY=1 bash -c '
    source "$1"
    workspace_configured() { :; }; workspace_migrate_runtime_config() { :; }
    workspace_main_model() { printf "m\n"; }; workspace_compose() { :; }
    workspace_task_manager() { printf "todoist\n"; }
    workspace_start_hermes_gateway_proxy() { :; }; workspace_start_hermes_dashboard_proxy() { :; }
    workspace_start_hermes_private_proxy() { :; }; dsh_workspace_start() { :; }
    workspace_tailnet_suffix() { printf "example.ts.net\n"; }
    workspace_tailscale_services_configured() { return 1; }
    tailscale() { return 1; }
    workspace_start >/dev/null 2>&1 && printf "started\n" || printf "failed\n"
    grep -E "^(HERMES_URL|N8N_URL|WORKSPACE_TAILSCALE_MODE)=" "$WORKSPACE_ENV_FILE"
  ' _ "$SPARK")
  rm -rf "$tmp"
  [[ "$out" == $'failed\nHERMES_URL=https://hermes.example.ts.net\nN8N_URL=https://n8n.example.ts.net\nWORKSPACE_TAILSCALE_MODE=services' ]] ||
    { printf '%s\n' "$out"; return 1; }
}

test_workspace_detects_openshell_service_forwards() {
  local out
  out=$(bash -c '
    source "$1"
    openshell() { printf "No active forwards.\n"; }
    pgrep() { [[ "openshell forward service hermes --target-port $port --target-host 127.0.0.1" =~ $2 || "$port" == both ]]; }
    port=both; workspace_hermes_forwards_ready && printf "both "
    port=18789; workspace_hermes_forwards_ready || printf "one"
  ' _ "$SPARK")
  [[ "$out" == "both one" ]]
}

test_workspace_connects_hermes_api_with_a_provider_profile() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local out expected
  out=$(bash -c '
    source "$1"
    fake_type="" fake_attached="" fake_env="" has_profile=0 import_rc=0
    workspace_openshell_providers_v2_enabled() { :; }
    workspace_restart_hermes_sandbox() { printf "restart\n" >&3; fake_env=1; }
    workspace_hermes_gateway_has_env() { [[ -n "$fake_env" ]]; }
    skill() { printf "skill\n" >&3; }
    openshell() {
      case "$*" in
        "provider profile export "*) [[ "$has_profile" == 1 ]]; return ;;
        "provider list"*) [[ -z "$fake_type" ]] || printf "[{\"name\":\"spark-todoist\",\"type\":\"%s\"}]\n" "$fake_type"; return 0 ;;
        "sandbox provider list"*) [[ -z "$fake_attached" ]] || printf "spark-todoist  x  1\n"; return 0 ;;
        "provider profile import "*)
          printf "import %s\n" "$(grep -E "^id:|host:|port:|env_vars:" "$5" | tr -s " \n" " ")" >&3
          return "$import_rc" ;;
      esac
      [[ "$*" != *secret* ]] || printf "LEAK " >&3
      printf "%s token=%s\n" "$*" "${TODOIST_API_TOKEN:-}" >&3
    }
    connect() { printf -- "-\n" >&3; workspace_connect_hermes_api spark-todoist TODOIST_API_TOKEN secret api.todoist.com 443 rule skill >/dev/null 2>&1 || printf "failed\n" >&3; }
    exec 3>&1
    connect
    fake_type=generic fake_attached=1 fake_env="" has_profile=1; connect
    fake_type=spark-todoist-v1; connect
    fake_env=""; connect
    fake_type="" fake_attached="" fake_env="" has_profile=0 import_rc=1; connect
  ' _ "$SPARK")
  expected=$'-
import id: spark-todoist-v1 env_vars: [TODOIST_API_TOKEN] - host: api.todoist.com port: 443 
provider create --name spark-todoist --type spark-todoist-v1 --credential TODOIST_API_TOKEN token=secret
sandbox provider attach hermes spark-todoist token=
policy update hermes --add-endpoint api.todoist.com:443:read-write:rest:enforce --binary /usr/bin/curl --rule-name rule --wait token=
skill\nrestart
-
sandbox provider detach hermes spark-todoist token=
provider delete spark-todoist token=
provider create --name spark-todoist --type spark-todoist-v1 --credential TODOIST_API_TOKEN token=secret
sandbox provider attach hermes spark-todoist token=
policy update hermes --add-endpoint api.todoist.com:443:read-write:rest:enforce --binary /usr/bin/curl --rule-name rule --wait token=
skill\nrestart
-
provider update spark-todoist --credential TODOIST_API_TOKEN token=secret
policy update hermes --add-endpoint api.todoist.com:443:read-write:rest:enforce --binary /usr/bin/curl --rule-name rule --wait token=
skill
-
provider update spark-todoist --credential TODOIST_API_TOKEN token=secret
policy update hermes --add-endpoint api.todoist.com:443:read-write:rest:enforce --binary /usr/bin/curl --rule-name rule --wait token=
skill\nrestart
-
import id: spark-todoist-v1 env_vars: [TODOIST_API_TOKEN] - host: api.todoist.com port: 443 
provider create --name spark-todoist --type generic --credential TODOIST_API_TOKEN token=secret
sandbox provider attach hermes spark-todoist token=
policy update hermes --add-endpoint api.todoist.com:443:read-write:rest:enforce --binary /usr/bin/curl --rule-name rule --wait token=
skill\nrestart'
  [[ "$out" == "$expected" ]] || { diff <(printf '%s\n' "$expected") <(printf '%s\n' "$out"); return 1; }
}

test_workspace_restores_hermes_state_into_new_sandbox() {
  local tmp dir out
  tmp=$(mktemp -d); dir=$(make_hermes_backup "$tmp")
  mkdir -p "${tmp}/sandbox/.hermes/runtime" "${tmp}/sandbox/.hermes/skills/bundled" "${tmp}/sandbox/.hermes/plugins"
  printf 'new\n' > "${tmp}/sandbox/.hermes/skills/bundled/SKILL.md"
  printf 'model: main\n' > "${tmp}/sandbox/.hermes/config.yaml"
  chmod 770 "${tmp}/sandbox/.hermes" "${tmp}/sandbox/.hermes/runtime"
  # Hermes already created its database in the new sandbox.
  python3 -I -c 'import sqlite3, sys; db = sqlite3.connect(sys.argv[1]); db.execute("create table sessions (id text)"); db.commit()' \
    "${tmp}/sandbox/.hermes/runtime/state.db"
  out=$(HOME="$tmp" bash -c '
    source "$1"
    workspace_hermes_python_binary() { command -v python3; }
    openshell() { [[ "$1 $2 $3" == "sandbox upload hermes" ]] && cp "$4" "$HOME$5"; }
    nemohermes() {
      while [[ "$1" != -- ]]; do shift; done
      shift
      "$1" "$2" "$3" "$HOME$4" "$HOME$5"
    }
    workspace_restore_hermes_state "$2" || exit 1
    cd "$HOME/sandbox" && find . -type f | LC_ALL=C sort | tr "\n" " "
    cat .hermes/SOUL.md .hermes/config.yaml
    python3 -I -c "import os, sqlite3, stat; print(sqlite3.connect(\".hermes/runtime/state.db\").execute(\"select count(*) from sessions\").fetchone()[0], *(oct(stat.S_IMODE(os.stat(p).st_mode)) for p in (\".hermes\", \".hermes/runtime\", \".hermes/skills/mine\", \".hermes/SOUL.md\")))"
  ' _ "$SPARK" "$dir")
  rm -rf "$tmp"
  [[ "$out" == "./.hermes/SOUL.md ./.hermes/config.yaml ./.hermes/plugins/own/plugin.yaml ./.hermes/runtime/state.db ./.hermes/skills/mine/SKILL.md soul"$'\n'"model: main"$'\n'"2 0o770 0o770 0o2770 0o660" ]] ||
    { printf '%s\n' "$out"; return 1; }
}

test_update_rebuilds_sandbox_only_when_another_nemohermes_built_it() {
  local tmp fake_bin check calls current
  check=$'Current NemoHermes version: 0.0.148\nLatest maintained version: 0.0.148\nUpdate available:         no'
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  make_nemohermes_workspace_env "${tmp}/home"; mkdir -p "${tmp}/home/.nemoclaw"
  printf '{"sandboxes":{"hermes":{"nemoclawVersion":"0.1.0"}}}\n' > "${tmp}/home/.nemoclaw/sandboxes.json"
  printf 'y\n' | HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_NEMOHERMES_FILE="${tmp}/nemohermes.log" \
    FAKE_NEMOHERMES_UPDATE_CHECK="$check" FAKE_NEMOHERMES_VERSION='nemohermes v0.0.148' \
    "$SPARK" update --nemohermes >/dev/null 2>&1
  calls=$(grep -E '^(update --yes|hermes rebuild)' "${tmp}/nemohermes.log" || true)
  printf '{"sandboxes":{"hermes":{"nemoclawVersion":"v0.0.148"}}}\n' > "${tmp}/home/.nemoclaw/sandboxes.json"
  current=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_NEMOHERMES_UPDATE_CHECK="$check" FAKE_NEMOHERMES_VERSION='nemohermes v0.0.148' \
    "$SPARK" update --nemohermes </dev/null 2>&1)
  rm -rf "$tmp"
  [[ "$calls" == "hermes rebuild --yes" ]] &&
    [[ "$current" == *"NemoHermes is up to date"* ]]
}

test_update_does_not_suggest_ngc_downgrade() {
  local tmp fake_bin out current_tag
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  current_tag="$(date +%y.%m)-py3"
  cat > "${fake_bin}/curl" <<EOF
#!/usr/bin/env bash
printf 'VERSION="%s"\\n' "$SPARK_VERSION"
EOF
  chmod +x "${fake_bin}/curl"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" \
    FAKE_DOCKER_IMAGE="nvcr.io/nvidia/vllm:${current_tag}" \
    "$SPARK" update </dev/null 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"NGC vLLM is up to date (${current_tag})"* ]] &&
    [[ "$out" != *"NGC vLLM: ${current_tag} →"* ]]
}

test_models_recommend_vllm() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified \
    SPARK_TOTAL_MEM_GB=121 "$SPARK" models recommend 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Recommended models"* ]] &&
    [[ "$out" == *"RedHatAI/Qwen3.6-35B-A3B-NVFP4"* ]] &&
    [[ "$out" == *"spark run"* ]]
}

test_uninstall_purge_removes_state() {
  local tmp fake_bin out gone
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark/workspace" \
    "${tmp}/home/.local/share/spark/workspace" \
    "${tmp}/home/.cache/huggingface/hub/models--Org--Alpha/snapshots/1"
  printf '%s\n' 'x' > "${tmp}/home/.config/spark/workspace/secrets.env"
  printf '%s\n' 'services: {}' > "${tmp}/home/.config/spark/workspace/docker-compose.yml"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" uninstall --yes --purge-models --keep-binary 2>&1)
  [[ ! -e "${tmp}/home/.config/spark" && ! -e "${tmp}/home/.local/share/spark/workspace" && ! -e "${tmp}/home/.cache/huggingface/hub/models--Org--Alpha" ]] && gone=1 || gone=0
  rm -rf "$tmp"
  [[ "$gone" -eq 1 ]] && [[ "$out" == *"spark-managed state removed"* ]]
}

test_reinstall_dry_run() {
  local tmp fake_bin out mutated=0
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" reinstall --dry-run --yes --purge-models 2>&1)
  [[ ! -d "${tmp}/home/.config/spark" ]] && mutated=1
  rm -rf "$tmp"
  [[ "$mutated" -eq 0 ]] && [[ "$out" == *"spark reinstall dry run"* ]] && [[ "$out" == *"would run: spark setup --yes"* ]]
}

test_gateway_stop_when_none() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" "$SPARK" gateway stop 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"No running gateway"* ]]
}

test_gateway_status_running() {
  command -v jq >/dev/null 2>&1 || { printf "skip - jq not installed\n"; return 0; }
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  printf '%s\n' '{"enabled":true,"port":4000,"providers":{"vllm":{"enabled":true}}}' > "${tmp}/home/.config/spark/gateway.json"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" FAKE_NAMES='spark-litellm\n' "$SPARK" gateway status 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"LiteLLM: ready"* ]] && [[ "$out" == *"Provider: vllm"* ]]
}

test_status_ollama_lists() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  mkdir -p "${tmp}/home/.config/spark"
  printf '%s\n' '{"enabled":true,"port":4000,"providers":{"ollama":{"enabled":true,"models":["qwen3:30b"]}}}' > "${tmp}/home/.config/spark/gateway.json"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama \
    FAKE_DOCKER_INFO_EXIT=0 FAKE_NAMES='spark-litellm\n' FAKE_OLLAMA_UP=1 \
    FAKE_LITELLM_MODELS='{"data":[{"id":"ollama_chat/qwen3:30b"}]}' \
    FAKE_OLLAMA_PS="NAME\tID\nqwen3:30b\tabc\n" "$SPARK" status 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Served models"* ]] && [[ "$out" == *"qwen3:30b"* ]] &&
    [[ "$out" == *"Direct:  http://localhost:11434/api"* ]] &&
    [[ "$out" == *"Gateway: http://localhost:4000/v1 · model ollama_chat/qwen3:30b · routed"* ]] &&
    [[ "$out" == *"Engine: Ollama"* ]] &&
    [[ "$out" != *"Agent workspace"* ]]
}

test_stop_ollama_unloads() {
  local tmp fake_bin out
  tmp=$(mktemp -d); fake_bin="${tmp}/bin"; make_fake_bin "$fake_bin"
  out=$(HOME="${tmp}/home" PATH="${fake_bin}:$PATH" SPARK_BACKEND=ollama \
    FAKE_OLLAMA_PS="NAME\tID\nqwen3:30b\tabc\n" "$SPARK" stop qwen3:30b 2>&1)
  rm -rf "$tmp"
  [[ "$out" == *"Unloaded qwen3:30b"* ]]
}

run_test "architecture command maps core boundaries" test_architecture_command_maps_core_boundaries
run_test "failed startup stops Docker restart loop" test_startup_unrecoverable_stops_restart_loop
run_test "benchmark auto-selects one running model" test_benchmark_auto_selects_single_model
run_test "memory utilization accepts legacy leading decimal" test_mem_util_accepts_leading_decimal_point
run_test "benchmark requires --model without a TTY" test_benchmark_requires_model_when_noninteractive
run_test "benchmark interactively selects a running model" test_benchmark_interactively_selects_model
run_test "benchmark runs GuideLLM and writes metadata" test_benchmark_runs_guidellm_and_writes_manifest
run_test "single-file build matches modules" test_single_file_build_matches_modules
run_test "source guard loads functions without dispatch" test_source_guard_loads_without_dispatch
run_test "workspace generates Super Productivity alternative" test_super_productivity_workspace_files
run_test "workspace generates Todoist alternative" test_todoist_workspace_files
run_test "workspace preserves custom Super Productivity pins" test_super_productivity_custom_pins_are_preserved
run_test "workspace reconciles pre-baseline SuperSync migrations" test_supersync_reconciles_pre_baseline_migration_history
run_test "workspace baseline reconciliation is idempotent" test_supersync_baseline_reconciliation_is_idempotent
run_test "workspace baseline reconciliation fails closed without history" test_supersync_baseline_reconciliation_fails_closed_without_history
run_test "workspace checks SuperSync user through stdin SQL" test_supersync_user_ready_uses_stdin_query
run_test "SuperSync setup creates initial passkey enrollment URL" test_supersync_initial_passkey_enrollment_url
run_test "SuperSync access is shown only in a temporary pager" test_super_productivity_sync_access_uses_temporary_pager
run_test "Super Productivity onboarding verifies two-way sync" test_super_productivity_onboarding_verifies_round_trip
run_test "Super Productivity onboarding retries verification in place" test_super_productivity_onboarding_retries_verification_in_place
run_test "Workspace summary shows Super Productivity resume guidance" test_workspace_summary_uses_super_productivity_resume_hint
run_test "Super Productivity onboarding requires an interactive terminal" test_super_productivity_onboarding_requires_interactive_terminal
run_test "workspace preserves legacy Postgres mount" test_workspace_preserves_legacy_postgres_mount
run_test "Super Productivity rejects insecure ports mode" test_super_productivity_rejects_http_ports_mode
run_test "workspace always asks and confirms task manager migration" test_workspace_interactive_task_manager_selector
run_test "workspace requires task manager in non-interactive setup" test_workspace_requires_explicit_noninteractive_task_manager
run_test "workspace detects remote task manager" test_workspace_remote_task_manager_detection
run_test "workspace distinguishes persisted and requested task managers" test_workspace_persisted_task_manager_ignores_runtime_override
run_test "workspace scopes Vikunja secret guard to Vikunja data" test_workspace_vikunja_secret_is_manager_scoped
run_test "workspace selects abandoned task manager for teardown" test_workspace_selects_abandoned_task_manager_for_teardown
run_test "workspace task manager teardown removes images" test_workspace_task_manager_teardown_removes_images
run_test "workspace task manager teardown covers services and data" test_workspace_task_manager_teardown_covers_services_and_data
run_test "workspace task manager teardown stops before data removal" test_workspace_task_manager_teardown_stops_before_data_removal
run_test "workspace task manager teardown removes Hermes access" test_workspace_task_manager_teardown_removes_hermes_access
run_test "workspace task manager teardown drops database and role" test_workspace_task_manager_teardown_drops_database_and_role
run_test "workspace task manager teardown waits and retries" test_workspace_task_manager_teardown_waits_and_retries
run_test "workspace task manager teardown covers all transitions" test_workspace_task_manager_teardown_covers_all_transitions
run_test "workspace task manager teardown rejects broad paths" test_workspace_remove_managed_path_rejects_broad_targets
run_test "doctor reports missing NGC image without aborting" test_doctor_reports_no_ngc_image
run_test "doctor skips blocked NGC vLLM image" test_doctor_skips_blocked_ngc_vllm_image
run_test "SPARK_VLLM_IMAGE overrides detected image" test_vllm_image_override_wins
run_test "alias create preserves dash-prefixed arguments" test_alias_create_preserves_dash_prefixed_args
run_test "alias list renders a sorted aligned table" test_alias_list_renders_aligned_sorted_table
run_test "alias remove accepts multiple names atomically" test_alias_remove_accepts_multiple_names
run_test "alias set replaces any launch argument and keeps rollback" test_alias_set_replaces_settings_and_keeps_rollback
run_test "alias run applies one-off arguments without saving" test_alias_run_applies_one_off_settings_without_saving
run_test "captured alias pins image/env and accepts safe overrides" test_alias_capture_replays_image_env_and_operational_overrides
run_test "vLLM launch paths stay centralized" test_vllm_launch_paths_are_centralized
run_test "alias capture rejects secret-bearing vLLM flags" test_alias_capture_rejects_secret_flags
run_test "guided alias backend mismatch fails closed" test_alias_backend_mismatch_fails_closed
run_test "v2 bundles support integrated speculation and no speculation" test_bundle_v2_accepts_integrated_and_no_speculation
run_test "bundle revision identity includes file and directory permissions" test_bundle_revision_hash_tracks_permissions
run_test "System One bundle launches its custom runtime with bounded memory" test_systemone_bundle_launch_uses_custom_runtime
run_test "System One bundle preserves the chat main selection" test_systemone_bundle_cannot_replace_chat_main
run_test "OCR bundle launches pinned, offline and restarted by Docker" test_ocr_bundle_launches_pinned_and_restarts_with_docker
run_test "OCR relaunched on another port moves only its LiteLLM route" test_ocr_relaunch_on_another_port_moves_only_its_route
run_test "OCR is refused as main before anything changes" test_ocr_is_refused_as_main_before_any_change
run_test "OCR left as main is never published nor stopped" test_ocr_stale_main_is_never_published_nor_stopped
run_test "OCR alias captures and replays its bundle" test_ocr_alias_capture_replays_its_bundle
run_test "OCR launched without its bundle is not a chat model" test_ocr_without_its_bundle_is_not_a_chat_model
run_test "ocr is reserved as an instance name for the OCR model" test_ocr_instance_name_is_reserved
run_test "OCR reservation counts when sizing the chat model" test_ocr_reservation_counts_for_the_chat_model
run_test "port checks see foreign containers and listeners" test_port_in_use_sees_foreign_containers_and_listeners
run_test "a port held outside Spark is never launched on" test_port_held_outside_spark_is_never_launched_on
run_test "stop and logs without argument skip the OCR" test_stop_and_logs_without_argument_skip_the_ocr
run_test "status lists the OCR but needs a chat model to be operational" test_status_ocr_alone_is_listed_but_not_operational
run_test "dashboard still suggests a chat model beside the OCR" test_dashboard_ocr_alone_still_suggests_a_chat_model
run_test "benchmark never selects the OCR" test_benchmark_never_selects_the_ocr
run_test "System One bundle validates its API and launcher" test_systemone_bundle_validates_api_and_runtime
run_test "System One aliases capture and replay the custom runtime" test_systemone_alias_capture_replays_custom_runtime
run_test "bundle archives preserve permissions and symlinks under a restrictive umask" test_bundle_archive_preserves_metadata
run_test "bundle aliases reuse an available immutable image without rebuilding" test_bundle_pin_reuses_image_without_build
run_test "bundle retries execute the adjusted concurrency and graph mode" test_bundle_startup_retries_use_effective_arguments
run_test "bundle capture replays live settings after runtime adjustment" test_bundle_capture_uses_live_arguments_after_adjustment
run_test "initializers reuse artifacts and dry-run stays read-only" test_bundle_initializer_reuses_artifact_and_dry_run_is_read_only
run_test "initializer failure preserves services and retry succeeds" test_bundle_initializer_failure_preserves_running_service_and_can_retry
run_test "model resolver honors pinned revisions" test_model_resolution_honors_requested_revision
run_test "prepared aliases retain recipe revision and local model source" test_prepared_bundle_alias_replays_pinned_revision_and_local_path
run_test "engine KV observations expire after restart" test_engine_memory_observations_expire_after_restart
run_test "built-in bundle catalog is embedded and valid" test_bundle_catalog_embeds_and_validates_builtin
run_test "bundle remove accepts multiple imported names" test_bundle_remove_accepts_multiple_names
run_test "bundle validation requires every patch to be declared and applied" test_bundle_validation_requires_declared_applied_patches
run_test "bundle sync validates the Git catalog and generated executable" test_bundle_sync_checks_git_catalog
run_test "bundle submit previews new and updated changes" test_bundle_submit_dry_run_prepares_new_and_updated_changes
run_test "bundle submit opens a confirmed draft PR" test_bundle_submit_opens_confirmed_draft_pr
run_test "bundle submit uses a fork without write permission" test_bundle_submit_uses_fork_without_write_permission
run_test "external bundle imports and every run checks Docker build cache" test_bundle_imports_external_folder_and_run_builds_with_docker_cache
run_test "bundle run resolves defaults and dynamic options" test_bundle_run_resolves_defaults_and_dynamic_options
run_test "alias create stores bundle plus adjustments" test_alias_create_from_bundle_stores_bundle_and_adjustments
run_test "doctor reports bad HF cache permissions" test_doctor_reports_bad_hf_cache_permissions
run_test "setup --check reports incomplete setup" test_setup_check_reports_incomplete
run_test "sudo file writes separate authentication from content" test_ctx_sudo_write_separates_password_from_content
run_test "setup --check reports Tailscale Funnel" test_setup_check_reports_tailscale_funnel
run_test "doctor reports Tailscale Funnel risk" test_doctor_reports_tailscale_funnel
run_test "doctor reports failed systemd-sysctl" test_doctor_reports_failed_systemd_sysctl
run_test "doctor rejects swap-gated earlyoom" test_doctor_rejects_swap_gated_earlyoom
run_test "doctor reports unbounded vLLM containers" test_doctor_reports_unbounded_vllm_container
run_test "Funnel detection ignores tailnet-only services" test_tailscale_funnel_ignores_tailnet_only_services
run_test "metrics start installs a loopback unit and publishes Serve /spark" test_metrics_start_installs_loopback_unit_and_publishes_serve_path
run_test "metrics start refuses a foreign Serve /spark handler" test_metrics_start_refuses_foreign_serve_path
run_test "metrics status and stop touch only the Spark Serve path" test_metrics_status_and_stop_touch_only_spark_path
run_test "metrics doctor reports an unhealthy service" test_metrics_doctor_reports_unhealthy_service
run_test "gateway access tolerates only the Spark metrics Serve path" test_gateway_access_tolerates_only_spark_metrics_path
run_test "doctor supports JSON, quiet, and failure exit codes" test_doctor_json_quiet_and_exit_codes
run_test "invalid --port fails during validation" test_invalid_port_fails_before_side_effects
run_test "dry-run uses JSON profiles without executing model data" test_dry_run_uses_json_profile_safely
run_test "docker run failure shows actionable error" test_docker_run_failure_shows_error
run_test "corrupt profile JSON reports error" test_corrupt_profile_reports_error
run_test "total memory detection returns a positive value" test_total_mem_detection_positive
run_test "memory reserved by need (weights + KV) → fraction" test_need_based_fraction
run_test "kv-cache-dtype fp8 halves KV cache" test_fp8_halves_kv
run_test "KV cache read from nested text_config" test_text_config_nested
run_test "missing KV fields warns without aborting" test_missing_kv_fields_warns_not_aborts
run_test "capacity verification aborts when it does not fit" test_capacity_verification_aborts
run_test "port auto-assignment skips a busy port" test_port_auto_skips_busy
run_test "gateway YAML has isolated per-model entries" test_gateway_yaml_per_model
run_test "instance names come from explicit naming flags" test_instance_names_generated_from_explicit_flags
run_test "alias launch uses alias instance name and a free port" test_alias_launch_uses_alias_instance_name_and_free_port
run_test "two instances of one model coexist; --force replaces one" test_two_instances_of_one_model_coexist_and_force_replaces_one
run_test "ambiguous model ref lists instances; legacy resolves" test_ambiguous_model_ref_lists_instances_and_legacy_resolves
run_test "stop/logs never resolve a missing instance by its slug" test_stop_and_logs_never_resolve_by_slug
run_test "stop/logs resolve exact instance, container, model id, legacy" test_stop_and_logs_resolve_exact_refs
run_test "gateway YAML routes named instances uniquely" test_gateway_yaml_routes_named_instances
run_test "status shows instance names and config" test_status_shows_instance_names_and_config
run_test "missing model with --no-pull errors clearly" test_missing_model_no_pull_errors
run_test "missing model with --dry-run errors clearly" test_missing_model_dry_run_errors
run_test "auto-pull: fits → downloads and starts" test_autopull_fits_downloads_and_starts
run_test "auto-pull: does not fit → downloads without starting" test_autopull_no_fit_download_only
run_test "stop <model> stops only that model" test_stop_specific_model
run_test "stop --all stops every model" test_stop_all
run_test "down stops models and gateway" test_down_stops_models_and_gateway
run_test "stop with no arg and many models asks which" test_stop_ambiguous_requires_target
run_test "status renders served models clearly" test_status_renders_served_models
run_test "status supports JSON, quiet, and operational exit codes" test_status_json_quiet_and_exit_codes
run_test "dashboard web writes product UI" test_dashboard_web_once_writes_product_ui
run_test "dashboard terminal renders product snapshot" test_dashboard_terminal_still_renders_snapshot
run_test "gateway add/remove toggles a provider" test_gateway_add_remove_provider
run_test "spark run --main publishes an alias target" test_run_main_publishes_alias_target
run_test "spark run --main reuses a ready target with stale or running previous main" test_run_main_reuses_ready_vllm_target
run_test "spark run --main leaves an unready target unpublished" test_run_main_does_not_publish_unready_target
run_test "spark run --main replaces the current vLLM main" test_run_main_replaces_current_vllm_main
run_test "spark run --main checks capacity after stopping current main" test_run_main_checks_capacity_after_stopping_current_main
run_test "spark run --main offers rollback after failure" test_run_main_failure_offers_and_accepts_rollback
run_test "spark run --main can decline rollback" test_run_main_failure_can_decline_rollback
run_test "pull (vllm) reports ready" test_pull_vllm_ready
run_test "pull bundle downloads its immutable model revision" test_pull_bundle_uses_pinned_revision
run_test "pull rejects mutable and conflicting revisions before download" test_pull_rejects_mutable_or_conflicting_revision
run_test "pull routes to Ollama on the ollama backend" test_pull_ollama_routes
run_test "list shows downloaded models" test_list_shows_models
run_test "list marks partial models" test_list_marks_partial_models
run_test "list ignores stale incomplete blobs" test_list_ignores_stale_incomplete_blobs
run_test "list reports empty cache" test_list_empty
run_test "rm removes the right model dir" test_rm_removes_the_right_dir
run_test "rm removes multiple models" test_rm_removes_multiple_models
run_test "rm missing model deletes none" test_rm_missing_model_deletes_none
run_test "rm reports delete failure" test_rm_reports_delete_failure
run_test "rm errors on a model not in cache" test_rm_not_found
run_test "logs on ollama points to the service logs" test_logs_ollama_message
run_test "logs errors when no container exists" test_logs_vllm_no_container
run_test "config sets and shows auto-update" test_config_set_and_show
run_test "config sets Hermes context" test_config_sets_hermes_context
run_test "update accepts zero-padded August month" test_update_accepts_zero_padded_august_month
run_test "update prompts workspace tool updates one by one" test_update_prompts_workspace_tool_updates_one_by_one
run_test "update skips images already at remote digest" test_update_skips_images_already_at_remote_digest
run_test "update parses human Buildx digest output" test_update_parses_human_buildx_digest_output
run_test "update uses supported NemoHermes check command" test_update_uses_supported_nemohermes_check_command
run_test "update checks active Super Productivity release" test_update_checks_active_super_productivity_release
run_test "update rebuilds active Super Productivity release" test_update_rebuilds_active_super_productivity_release
run_test "update flags limit checks and actions" test_update_flags_limit_checks_and_actions
run_test "update solo alias checks only spark" test_update_solo_alias_checks_only_spark
run_test "update does not suggest spark downgrade" test_update_does_not_suggest_spark_downgrade
run_test "update NemoHermes failure explains rebuild env" test_update_nemohermes_failure_explains_rebuild_env
run_test "update NemoHermes rebuild uses stored compatible key" test_update_nemohermes_rebuild_uses_stored_compatible_key
run_test "update detects a NemoHermes clone older than the maintained release" test_update_detects_nemohermes_clone_older_than_maintained_release
run_test "update installs NemoHermes before rebuilding the sandbox" test_update_installs_nemohermes_before_rebuilding_sandbox
run_test "update stops when the NemoHermes installer fails" test_update_stops_when_nemohermes_installer_fails
run_test "update starts Hermes before NemoHermes or stops" test_update_starts_hermes_before_nemohermes_or_stops
run_test "workspace renews a stale OpenShell client certificate" test_workspace_renews_openshell_client_certificate
run_test "Hermes recreation checks the backup first" test_workspace_recreate_hermes_checks_the_backup
run_test "Hermes recreation saves before removing and resumes" test_workspace_recreate_hermes_saves_before_removing_and_resumes
run_test "Hermes recreation deletes an unlabeled sandbox by its ID" test_workspace_recreate_hermes_deletes_unlabeled_sandbox_by_id
run_test "workspace finds the Hermes container of new OpenShell releases" test_workspace_finds_hermes_container_of_new_openshell
run_test "workspace accepts the Tailscale Services that it hosts" test_workspace_accepts_tailscale_services_hosted_here
run_test "workspace start keeps its URLs when the Tailscale check fails" test_workspace_start_keeps_urls_when_tailscale_check_fails
run_test "workspace detects OpenShell service forwards" test_workspace_detects_openshell_service_forwards
run_test "Hermes gets API tokens through a provider profile" test_workspace_connects_hermes_api_with_a_provider_profile
run_test "Hermes state is restored into a new sandbox" test_workspace_restores_hermes_state_into_new_sandbox
run_test "update rebuilds the sandbox only when another NemoHermes built it" test_update_rebuilds_sandbox_only_when_another_nemohermes_built_it
run_test "update does not suggest NGC downgrade" test_update_does_not_suggest_ngc_downgrade
run_test "models recommend suggests vLLM models" test_models_recommend_vllm
run_test "uninstall --purge-models removes spark state" test_uninstall_purge_removes_state
run_test "reinstall --dry-run plans clean setup" test_reinstall_dry_run
run_test "gateway stop reports when none running" test_gateway_stop_when_none
run_test "gateway status shows running + providers" test_gateway_status_running
run_test "status (ollama) lists pulled models" test_status_ollama_lists
run_test "stop (ollama) unloads a model" test_stop_ollama_unloads
run_test "detect: Apple Silicon → metal/ollama" test_detect_metal_on_apple_silicon
run_test "detect: arm64 NVIDIA → cuda-unified/vllm" test_detect_cuda_unified_on_arm_nvidia
run_test "detect: x86_64 NVIDIA → cuda-discrete/vllm" test_detect_cuda_discrete_on_x86_nvidia
run_test "detect: no GPU → cpu/ollama" test_detect_cpu_without_gpu
run_test "discrete GPU reserves from VRAM pool" test_discrete_uses_vram_pool
run_test "ollama run (dry) plans pull + gateway route" test_ollama_dry_run_plans_pull
run_test "ollama run pulls and enables gateway" test_ollama_run_pulls_and_enables_gateway
run_test "ollama oversized model warns and aborts on no" test_ollama_oversized_warns_aborts
run_test "ollama oversized model continues on yes" test_ollama_oversized_continue_yes
run_test "ollama backend blocks vLLM-only model" test_ollama_blocks_vllm_only_model
run_test "vllm backend blocks ollama-style tag" test_vllm_blocks_ollama_tag
run_test "dry-run shows fit options without aborting" test_dryrun_shows_fit_options
run_test "dry-run live available caps auto-fit" test_dryrun_live_available_caps_auto_fit
run_test "menu: choosing fp8 relaunches at 2x context" test_menu_choose_fp8_relaunches
run_test "menu: choosing auto relaunches at the auto context" test_menu_choose_auto_relaunches
run_test "menu: cancel aborts without starting" test_menu_cancel_aborts
run_test "auto-pull menu downloads + starts at chosen context" test_autopull_menu_downloads_at_choice
run_test "--mem too high suggests a smaller --mem" test_mem_override_suggests_mem
run_test "--mem advice refuses budgets smaller than model weights" test_mem_override_cannot_fit_weights
run_test "--mem advice includes declared bundle overhead" test_mem_override_cannot_fit_bundle_overhead
run_test "--mem ceiling rounds down and retains the requested alias" test_mem_ceiling_rounds_down_and_preserves_alias
run_test "per-container --memory limit present on unified" test_mem_limit_present_unified
run_test "per-container --memory limit absent on discrete" test_mem_limit_absent_discrete
run_test "per-container --memory limit absent with --no-mem-limit" test_mem_limit_absent_with_flag
run_test "vLLM runs as host user with user cache" test_vllm_runs_as_host_user_with_user_cache
run_test "per-container --memory limit honors warmup headroom env" test_mem_limit_headroom_env
run_test "default max-num-seqs cap is 100 (announced)" test_max_num_seqs_default
run_test "--max-num-seqs overrides the default" test_max_num_seqs_override
run_test "startup retries Mamba failure with lower --max-num-seqs" test_startup_retry_mamba
run_test "startup retries insufficient KV cache reservation" test_startup_retry_kv_memory
run_test "startup retries warmup OOM with more headroom" test_startup_retry_oom
run_test "unrecoverable startup aborts without retry" test_startup_unrecoverable_aborts
run_test "--no-wait launches without supervising" test_startup_no_wait
run_test "crash-looping launch fails fast with root cause and stops the container" test_startup_crash_loop_fails_fast
run_test "crash-looping launch with an unknown error reports its cause" test_startup_crash_loop_unknown_error_reports_cause
run_test "startup retries still fire after Docker restarted the container" test_startup_retries_survive_docker_restart
run_test "startup wait detects a growing restart count" test_await_startup_detects_restart_count
run_test "never-ready launch exits non-zero at the timeout" test_startup_timeout_exits_nonzero
run_test "ready and --no-wait launches still exit zero" test_startup_success_and_no_wait_exit_zero
run_test "alias capture refuses a run that is not serving" test_alias_capture_refuses_unhealthy_run
run_test "enforce-eager auto for MoE, not for dense" test_enforce_eager_auto_for_moe
run_test "HF MoE NVFP4 emits Marlin + atomic add" test_hf_moe_nvfp4_emits_marlin_atomic
run_test "HF inspector maps compressed-tensors NVFP4" test_hf_inspector_compressed_tensors_nvfp4_tag
run_test "HF inspector maps ModelOpt HF quant NVFP4" test_hf_inspector_modelopt_hf_quant_nvfp4_tag
run_test "HF inspector prefers recommended multiline command" test_hf_inspector_prefers_recommended_multiline_command_from_readme
run_test "HF inspector tools needs explicit tool-calling signal" test_hf_inspector_tools_requires_tool_calling_signal
run_test "Qwen3.5 uses qwen3_coder tool parser" test_qwen35_uses_qwen3_coder_tool_parser
run_test "run enables tool calling by default when a parser is known" test_run_enables_tools_by_default_when_parser_known
run_test "run without a tool parser launches without tools" test_run_without_tool_parser_launches_without_tools
run_test "tools default keeps alias and bundle arguments" test_tools_default_keeps_alias_and_bundle_args
run_test "Gemma4 uses gemma4 reasoning and tool parsers" test_gemma4_uses_gemma4_tool_and_reasoning_parsers
run_test "text-only uses vLLM JSON multimodal limit" test_text_only_uses_vllm_json_multimodal_limit
run_test "HF card recommended context wins" test_hf_card_context_wins
run_test "HF MTP auto-enables when supported" test_hf_mtp_auto_enables_when_supported
run_test "run forwards unknown vLLM arguments" test_run_forwards_unknown_vllm_arguments
run_test "run forwards vLLM arguments after separator" test_run_forwards_vllm_arguments_after_separator
run_test "passthrough speculation replaces Spark MTP default" test_run_passthrough_speculation_replaces_spark_mtp_default
run_test "run accepts explicit bfloat16 KV cache" test_run_accepts_explicit_bfloat16_kv_cache
run_test "HF MTP raises memory floor" test_hf_mtp_raises_memory_floor
run_test "HF recommended command maps stream interval" test_hf_stream_interval_from_recommended_command
run_test "HF recommended command maps quantization" test_hf_quantization_from_recommended_command
run_test "HF recommended official image uses its entrypoint" test_hf_recommended_official_image_entrypoint
run_test "HF recommended image falls back to local README" test_hf_recommended_image_falls_back_to_local_readme
run_test "MTP batched tokens override HF command" test_mtp_batched_tokens_overrides_recommended_command
run_test "Blackwell single-stream MTP uses flashinfer_cutlass + stream64" test_blackwell_single_stream_mtp_uses_flashinfer_cutlass_and_stream64
run_test "HF MTP launch sets batched tokens" test_hf_mtp_launch_sets_batched_tokens
run_test "HF KV FP8 question/recommendation" test_hf_kv_fp8_question_and_recommendation
run_test "KV FP8 override does not persist to profile" test_kv_fp8_override_does_not_persist_to_profile
run_test "dry-run explain shows HF source and flags" test_dry_run_explain_shows_hf_and_flags
run_test "CLI overrides win over HF metadata" test_hf_metadata_cli_overrides_win
run_test "calibrate dry-run lists candidate configs" test_calibrate_dry_run_lists_candidates
run_test "calibrate saves best config and run uses it" test_calibrate_saves_best_and_run_uses_it
run_test "numeric output ignores comma-decimal locale" test_numeric_output_ignores_comma_decimal_locale
run_test "stale profile schema auto-refreshes on run" test_profile_schema_autoregen
run_test "CUDA-graph calibration: try / stay-eager / use-graphs" test_cudagraph_calibration
run_test "warmup cache migrates legacy single-peak entries" test_warmup_legacy_migration
run_test "budget blocks stacking past total − OS reserve" test_budget_blocks_when_stacking
run_test "budget blocks a single model over the limit" test_budget_blocks_single_model
run_test "budget is larger on discrete (smaller OS reserve)" test_budget_larger_on_discrete
run_test "gateway routes Ollama via host.docker.internal on macOS" test_gateway_ollama_route_mac
run_test "gateway routes Ollama via localhost on Linux" test_gateway_ollama_route_linux
run_test "doctor runs Ollama checks on the ollama backend" test_doctor_ollama_backend
run_test "setup --host (ollama) reports ready" test_host_check_ollama_ready
run_test "setup --host (vllm) flags a missing GPU" test_host_check_vllm_no_gpu
run_test "setup --host flags missing OS hardening" test_host_check_hardening_missing
run_test "setup --host passes with hardening present" test_host_check_hardening_present
run_test "setup rejects swap-gated earlyoom configuration" test_earlyoom_rejects_swap_gated_configuration
run_test "setup repairs failed systemd-sysctl" test_swap_repairs_failed_systemd_sysctl
run_test "swap reconciled by total active swap" test_swap_reconcile_by_total
run_test "swap ready state is a no-op" test_swap_ready_no_mutation
run_test "swap trusts swapon when free reports zero" test_swap_swapon_wins_when_free_reports_zero
run_test "swap fixes swappiness only" test_swap_wrong_swappiness_reconciles
run_test "swap creates missing spark top-up" test_swap_missing_file_creates_topup
run_test "swap activates existing inactive spark file" test_swap_existing_inactive_file_activates
run_test "swap recreates active unused wrong-size file" test_swap_active_unused_wrong_size_recreates
run_test "swap refuses to resize active used file" test_swap_active_used_wrong_size_fails_safely
run_test "spark status shows live memory" test_status_live_memory
run_test "setup picker [1] routes to this machine" test_setup_picker_routes_to_host
run_test "setup --host never disables password SSH" test_setup_host_no_disable_password
run_test "setup --server installs the same set (parity)" test_setup_server_check_parity
run_test "setup rejects unknown flags" test_setup_unknown_flag_fails
run_test "setup --full --check runs workspace phase" test_setup_full_check_runs_workspace_phase
run_test "setup installs the OCR without prompts" test_setup_ocr_installs_without_prompts
run_test "setup launches the pinned OCR bundle and keeps main" test_setup_ocr_launches_pinned_bundle_and_keeps_main
run_test "remote setup installs the OCR with the target spark" test_setup_ocr_remote_uses_target_spark
run_test "setup --check reports the OCR without changes" test_setup_ocr_check_changes_nothing
run_test "setup relaunches the OCR only when it is down" test_setup_ocr_acts_on_state
run_test "setup skips the OCR without vLLM or Docker" test_setup_ocr_skips_without_vllm_or_docker
run_test "setup --full continues when the OCR fails" test_setup_ocr_failure_still_reaches_workspace
run_test "setup runs the OCR step last" test_setup_ocr_runs_last_on_every_target
run_test "doctor reports the OCR state" test_doctor_reports_ocr_state
run_test "logs without a model ignores the OCR" test_logs_default_ignores_ocr
run_test "repair restores the OCR after the chat model" test_repair_restores_ocr_after_chat_model
run_test "repair never uses the OCR as chat model" test_repair_never_uses_ocr_as_chat_model
run_test "setup --full continues after swap reconcile" test_setup_full_continues_after_swap_reconcile
run_test "help text tracks current CLI" test_help_text_tracks_current_cli
run_test "workspace help renders only as ws" test_workspace_help_and_command
run_test "workspace lifecycle start/stop replaces down" test_workspace_lifecycle_commands
run_test "workspace restart orders stop then start" test_workspace_restart_orders_stop_then_start
run_test "workspace pauses Hermes without docker update" test_workspace_pauses_hermes_without_docker_update
run_test "workspace replaces only a changed Hermes skill" test_workspace_replaces_only_a_changed_hermes_skill
run_test "workspace restart captures and discards the vLLM launch" test_workspace_restart_captures_launch_before_stop_and_discards_it
run_test "workspace migrates the Hermes model env to main" test_workspace_migrates_hermes_model_env_to_main
run_test "captured vLLM launch treats omitted KV mode as auto" test_captured_vllm_launch_defaults_omitted_kv_to_auto
run_test "model repair reuses the workspace restart snapshot" test_repair_uses_workspace_restart_snapshot
run_test "workspace repair is operator-triggered only" test_workspace_repair_is_operator_triggered_only
run_test "workspace detects Hermes MCP config drift" test_workspace_detects_hermes_mcp_config_drift
run_test "workspace repair rebuilds MCP drift and reconciles" test_workspace_repair_rebuilds_mcp_drift_and_reconciles
run_test "workspace repair force rebuild is explicit" test_workspace_repair_force_rebuild_is_explicit
run_test "workspace Hermes start uses official lifecycle" test_workspace_hermes_start_uses_official_lifecycle
run_test "workspace Hermes start recovers stopped agent gateway" test_workspace_hermes_start_recovers_stopped_agent_gateway
run_test "workspace bridge waits for delayed readiness" test_workspace_bridge_waits_for_delayed_readiness
run_test "workspace dashboard proxy rewrites Host on loopback" test_workspace_dashboard_proxy_rewrites_host_on_loopback
run_test "Hermes context modes follow vLLM limit" test_hermes_context_modes_follow_vllm_limit
run_test "Hermes web provider is DDG" test_hermes_web_provider_is_ddgs
run_test "Hermes session delete probe rolls back" test_hermes_session_delete_probe_is_rollback_safe
run_test "workspace listener check allows OpenShell gateway bridge" test_workspace_listener_check_allows_only_openshell_gateway_bridge
run_test "repair starts model with requested policy" test_repair_starts_model_with_requested_policy
run_test "repair defaults to LiteLLM main model" test_repair_defaults_to_litellm_main_model
run_test "repair restarts model without tool calling" test_repair_restarts_model_without_tool_calling
run_test "repair model requires expected tool parser" test_repair_model_tool_calling_requires_expected_parser
run_test "workspace Hermes runtime uses supported config writes" test_workspace_hermes_runtime_uses_supported_config_writes
run_test "Hermes runtime saves the context of the model" test_workspace_hermes_runtime_saves_the_model_context
run_test "workspace keeps images changed in the Compose file" test_workspace_keeps_images_changed_in_compose
run_test "workspace status uses Tailscale Services config" test_workspace_status_uses_tailscale_services_config
run_test "workspace restores OpenShell Hermes container name" test_workspace_restores_openshell_hermes_name
run_test "workspace setup --check does not write files" test_workspace_check_no_mutation
run_test "workspace setup --check preserves existing config" test_workspace_check_existing_config_no_mutation
run_test "workspace setup --check reports missing Compose plugin" test_workspace_check_reports_missing_compose_plugin
run_test "workspace setup model picker uses spark list data" test_workspace_model_tui_uses_list
run_test "workspace setup rejects partial model" test_workspace_rejects_partial_model
run_test "workspace setup waits for Hermes model" test_workspace_setup_waits_for_model
run_test "workspace setup rejects invalid Tailscale mode" test_workspace_setup_rejects_bad_tailscale_mode
run_test "workspace setup rejects invalid Docker image refs" test_workspace_setup_rejects_bad_image_ref
run_test "workspace setup rejects multiline secrets" test_workspace_setup_rejects_multiline_secret
run_test "workspace setup writes compose services without spark prefix" test_workspace_setup_writes_compose_names
run_test "workspace model choice skips the OCR model" test_workspace_model_choice_skips_ocr
run_test "workspace setup rejects the OCR model for Hermes" test_workspace_setup_rejects_ocr_model
run_test "setup --full rejects the OCR as Hermes model before installing" test_setup_full_rejects_ocr_model_before_installing
run_test "workspace setup registers and approves DSH unattended" test_workspace_setup_registers_dsh_on_first_run
run_test "workspace setup fast-paths healthy workspace" test_workspace_setup_healthy_fast_path_no_mutation
run_test "workspace setup repairs compose drift without Hermes onboard" test_workspace_setup_repairs_compose_drift_without_hermes_onboard
run_test "workspace setup backs up and normalizes invalid env" test_workspace_setup_backs_up_and_normalizes_invalid_env
run_test "workspace setup refuses missing secret with data" test_workspace_setup_refuses_missing_secret_with_data
run_test "workspace setup fails when Hermes onboard fails" test_workspace_setup_fails_when_hermes_onboard_fails
run_test "workspace setup fails when Hermes cannot delete sessions" test_workspace_setup_fails_when_session_deletion_is_broken
run_test "workspace setup updates stale NemoHermes" test_workspace_setup_updates_stale_nemohermes
run_test "workspace setup stops when NemoHermes update fails" test_workspace_setup_stops_when_nemohermes_update_fails
run_test "workspace setup verifies NemoHermes update postcondition" test_workspace_setup_accepts_successful_nemohermes_update_postcondition
run_test "workspace derives tailnet from Tailscale self DNSName" test_workspace_tailnet_from_self_dnsname
run_test "workspace setup requires tailnet URLs" test_workspace_setup_requires_tailnet_urls
run_test "workspace ports mode requires MagicDNS URLs" test_workspace_ports_requires_magicdns_urls
run_test "workspace supports Tailscale MagicDNS ports fallback" test_workspace_tailscale_ports_fallback
run_test "workspace setup updates old Tailscale for Services" test_workspace_setup_updates_old_tailscale_for_services
run_test "workspace setup defaults to services from ports workspace" test_workspace_setup_defaults_to_services_from_ports_workspace
run_test "workspace setup reports missing Tailscale Services HITL" test_workspace_setup_reports_missing_tailscale_services_hitl
run_test "workspace setup --yes does not fallback when Services are disabled" test_workspace_setup_yes_does_not_fallback_when_services_disabled
run_test "workspace setup reports pending Tailscale Service approval" test_workspace_setup_reports_tailscale_service_pending_approval
run_test "workspace waits for delayed Tailscale Service approval" test_workspace_waits_for_delayed_tailscale_service_approval
run_test "workspace setup reports missing Tailscale tag" test_workspace_setup_reports_missing_tailscale_tag
run_test "workspace setup reports missing Tailscale operator" test_workspace_setup_reports_missing_tailscale_operator
run_test "workspace setup interactively offers ports fallback when Services are disabled" test_workspace_setup_interactive_offers_ports_fallback_when_services_disabled
run_test "workspace setup explicit Services does not fall back to ports" test_workspace_setup_explicit_services_does_not_fall_back_to_ports
run_test "workspace setup blocks Tailscale Funnel" test_workspace_setup_blocks_tailscale_funnel
run_test "workspace setup resets Tailscale Funnel with flag" test_workspace_setup_resets_tailscale_funnel_with_flag
run_test "workspace setup --check reports Funnel without reset" test_workspace_setup_check_reports_funnel_without_reset
run_test "workspace setup repairs shared Postgres runtime" test_workspace_setup_repairs_shared_postgres_runtime
run_test "workspace setup fails when Vikunja token creation fails" test_workspace_setup_fails_when_vikunja_token_creation_fails
run_test "workspace setup waits for Vikunja CLI" test_workspace_setup_waits_for_vikunja_cli
run_test "workspace setup creates Hermes bot" test_workspace_setup_creates_hermes_bot
run_test "workspace setup requires Hermes Vikunja API access" test_workspace_setup_requires_hermes_vikunja_api_access
run_test "workspace setup resolves Unicode Vikunja user ID" test_workspace_setup_resolves_unicode_vikunja_user_id
run_test "workspace setup shares projects with Hermes bot" test_workspace_setup_shares_projects_with_hermes_bot
run_test "workspace rejects regular-user token for Hermes" test_workspace_rejects_regular_user_token_for_hermes
run_test "workspace rejects bot owned by another user" test_workspace_rejects_bot_owned_by_another_user
run_test "workspace setup never persists human password on Vikunja failure" test_workspace_setup_never_persists_human_password_on_vikunja_failure
run_test "workspace setup preserves existing secrets" test_workspace_setup_preserves_existing_secrets
run_test "workspace setup missing required values does not pollute env" test_workspace_setup_missing_required_values_do_not_pollute_env
run_test "workspace setup generates, prints, and forgets human passwords" test_workspace_setup_generates_prints_and_forgets_passwords
run_test "workspace setup accepts password flags and files" test_workspace_setup_accepts_password_flags_and_files
run_test "workspace setup prompts for existing Vikunja password" test_workspace_setup_prompts_for_existing_vikunja_password
run_test "workspace setup prompts for existing n8n password" test_workspace_setup_prompts_for_existing_n8n_password
run_test "workspace credentials command is removed" test_workspace_credentials_command_removed
run_test "workspace setup rejects removed SMTP" test_workspace_setup_rejects_removed_smtp
run_test "workspace setup removes legacy SMTP" test_workspace_setup_removes_legacy_smtp
run_test "workspace recover changes Vikunja password" test_workspace_recover_vikunja
run_test "workspace recover changes n8n password" test_workspace_recover_n8n
run_test "workspace recover fails after two login attempts" test_workspace_recover_n8n_fails_after_two_login_attempts
run_test "workspace recover requires supported n8n" test_workspace_recover_n8n_requires_supported_version
run_test "workspace setup repairs polluted required env values" test_workspace_setup_repairs_polluted_required_env_values
run_test "workspace setup cleans polluted env before missing value abort" test_workspace_setup_cleans_polluted_env_before_missing_value_abort
run_test "workspace setup --remote delegates to remote spark" test_workspace_remote_delegates
run_test "workspace setup --remote delegates credentials safely" test_workspace_remote_delegates_credentials
run_test "workspace setup --remote --check does not forward credentials" test_workspace_remote_check_does_not_forward_credentials
run_test "workspace doctor --remote delegates doctor" test_workspace_doctor_remote_delegates_doctor
run_test "workspace doctor --strict --remote delegates doctor" test_workspace_doctor_remote_delegates_strict
run_test "workspace doctor checklist passes" test_workspace_doctor_checklist_passes
run_test "workspace doctor flags stale NemoHermes release" test_workspace_doctor_flags_stale_nemohermes_release
run_test "workspace setup keeps Hermes dashboard on loopback" test_workspace_setup_keeps_hermes_dashboard_on_loopback
run_test "workspace doctor --strict checks pinned images only" test_workspace_doctor_strict_checks_pinned_images
run_test "workspace doctor --strict flags latest images" test_workspace_doctor_strict_flags_latest_images
run_test "workspace doctor --json emits structured checks" test_workspace_doctor_json
run_test "workspace doctor quiet and unconfigured summary" test_workspace_doctor_quiet_and_unconfigured_summary
run_test "workspace status renders containers and Agent workspace" test_workspace_status_renders_containers_and_agent_workspace
run_test "workspace status supports JSON, quiet, and containers" test_workspace_status_json_quiet_and_containers
run_test "workspace doctor flags public host listener" test_workspace_doctor_flags_public_host_listener
run_test "workspace doctor rejects public bind addr allowlist" test_workspace_doctor_rejects_public_bind_addr_allowlist
run_test "workspace doctor rejects non-Tailscale host listener allowlist" test_workspace_doctor_rejects_non_tailscale_host_listener_allowlist
run_test "workspace doctor rejects public Compose bind" test_workspace_doctor_rejects_public_compose_bind
run_test "workspace doctor rejects non-Tailscale ports bind" test_workspace_doctor_rejects_non_tailscale_ports_bind
run_test "workspace doctor flags public Docker port" test_workspace_doctor_flags_public_docker_port
run_test "workspace doctor flags Vikunja doctor failure" test_workspace_doctor_flags_vikunja_doctor_failure
run_test "workspace doctor accepts writable Vikunja group mismatch" test_workspace_doctor_accepts_writable_vikunja_group_mismatch
run_test "workspace doctor flags stale Vikunja token status" test_workspace_doctor_flags_stale_vikunja_token_status
run_test "workspace doctor requires Vikunja user/email same row" test_workspace_doctor_requires_vikunja_user_and_email_same_row
run_test "workspace doctor rejects Vikunja user substring match" test_workspace_doctor_rejects_vikunja_user_substring_match
run_test "workspace doctor rejects manual localhost URLs" test_workspace_doctor_rejects_manual_localhost_urls
run_test "workspace doctor flags public config dir" test_workspace_doctor_flags_public_config_dir
run_test "workspace doctor flags stale service URLs" test_workspace_doctor_flags_stale_service_urls
run_test "workspace doctor rejects wrong tailnet URLs" test_workspace_doctor_rejects_wrong_tailnet_urls
run_test "workspace doctor rejects stale ports URLs" test_workspace_doctor_rejects_stale_ports_urls
run_test "workspace doctor rejects stale ports DNS name" test_workspace_doctor_rejects_stale_ports_dns_name
run_test "workspace doctor flags stale n8n owner status" test_workspace_doctor_flags_stale_n8n_owner_status
run_test "workspace doctor flags stored human password" test_workspace_doctor_flags_stored_human_password
run_test "workspace doctor flags duplicate credentials" test_workspace_doctor_flags_duplicate_credentials
run_test "workspace doctor flags invalid secrets env" test_workspace_doctor_flags_invalid_secrets_env
run_test "workspace doctor flags invalid service env" test_workspace_doctor_flags_invalid_service_env
run_test "workspace doctor flags wrong n8n cookie mode" test_workspace_doctor_flags_wrong_n8n_cookie_mode
run_test "workspace doctor flags non-idempotent Postgres init" test_workspace_doctor_flags_non_idempotent_postgres_init
run_test "workspace doctor flags missing Postgres runtime DB" test_workspace_doctor_flags_missing_postgres_runtime_db
run_test "workspace doctor flags missing LiteLLM route" test_workspace_doctor_flags_missing_litellm_route
run_test "workspace doctor flags LiteLLM smoke failure" test_workspace_doctor_flags_litellm_smoke_failure
run_test "workspace doctor flags wrong NemoHermes route" test_workspace_doctor_flags_wrong_nemohermes_route
run_test "workspace doctor flags split Hermes model config" test_workspace_doctor_flags_split_hermes_model_config
run_test "workspace doctor flags wrong LiteLLM main target" test_workspace_doctor_flags_wrong_main_target
run_test "workspace doctor flags NemoHermes doctor failure" test_workspace_doctor_flags_nemohermes_doctor_failure
run_test "workspace doctor flags MCP drift and dead forwards" test_workspace_doctor_flags_mcp_drift_and_dead_forwards
run_test "workspace doctor flags missing Tailscale Service registration" test_workspace_doctor_flags_missing_tailscale_service_registration
run_test "workspace doctor flags Tailscale Serve disabled" test_workspace_doctor_flags_tailscale_serve_disabled
run_test "workspace doctor flags Tailscale Service host not advertised" test_workspace_doctor_flags_tailscale_service_host_not_advertised
run_test "workspace doctor flags wrong NemoClaw policy" test_workspace_doctor_flags_wrong_nemoclaw_policy
run_test "workspace doctor flags wrong Hermes dashboard URL" test_workspace_doctor_flags_wrong_hermes_dashboard_url
run_test "workspace doctor flags missing Tailscale Service config" test_workspace_doctor_flags_missing_tailscale_service_config
run_test "workspace doctor flags Tailscale Funnel enabled" test_workspace_doctor_flags_tailscale_funnel_enabled
run_test "workspace doctor rejects public Tailscale Service target" test_workspace_doctor_rejects_public_tailscale_service_target
run_test "workspace doctor rejects swapped Tailscale Service ports" test_workspace_doctor_rejects_swapped_tailscale_service_ports
run_test "workspace doctor accepts multiline Tailscale Service JSON" test_workspace_doctor_accepts_multiline_tailscale_service_json
run_test "workspace doctor accepts Tailscale services endpoint JSON" test_workspace_doctor_accepts_tailscale_services_endpoint_json
run_test "workspace doctor flags invalid compose config" test_workspace_doctor_flags_invalid_compose_config
run_test "workspace doctor flags missing runtime hardening" test_workspace_doctor_flags_missing_runtime_hardening
run_test "workspace backup writes manifest and verifies" test_workspace_backup_manifest_and_verify
run_test "workspace backup requires configured workspace" test_workspace_backup_requires_config
run_test "workspace backup --verify rejects extra args" test_workspace_backup_verify_rejects_extra_args
run_test "workspace logs requires configured workspace" test_workspace_logs_requires_config
run_test "workspace backup --verify flags missing Hermes marker" test_workspace_backup_verify_flags_missing_hermes_marker
run_test "workspace backup --verify flags public backup file" test_workspace_backup_verify_flags_public_backup_file
run_test "workspace backup --verify flags checksum mismatch" test_workspace_backup_verify_flags_checksum_mismatch
run_test "workspace backup --verify flags missing checksum entry" test_workspace_backup_verify_flags_missing_checksum_entry
run_test "workspace backup --verify flags unexpected checksum entry" test_workspace_backup_verify_flags_unexpected_checksum_entry
run_test "workspace removed commands are unknown" test_workspace_removed_commands_are_unknown
run_test "workspace setup accepts Todoist token and creates Hermes label" test_workspace_setup_accepts_todoist_token
run_test "workspace setup fails when Todoist Hermes label cannot be created" test_workspace_setup_fails_when_todoist_label_creation_fails
run_test "workspace setup rejects multiline Todoist token" test_workspace_setup_rejects_multiline_todoist_token
run_test "workspace setup rejects removed Vikunja token flag" test_workspace_setup_rejects_removed_vikunja_token_flag
run_test "workspace setup rerun bootstraps n8n owner" test_workspace_setup_rerun_bootstraps_n8n_owner
run_test "workspace setup uses only n8n 2.x login field" test_workspace_setup_uses_only_n8n_2x_login_field
run_test "workspace n8n creates and reuses Hermes folder" test_workspace_n8n_hermes_folder_create_and_reuse
run_test "workspace n8n rejects unsupported folder license" test_workspace_n8n_hermes_folder_rejects_unsupported_license
run_test "workspace n8n refuses duplicate Hermes folders" test_workspace_n8n_hermes_folder_refuses_duplicates

if [[ "$test_list_only" == "1" ]]; then
  (( selected > 0 ))
  exit
fi

printf "\n%d passed, %d failed (%d selected, %d eligible, %d discovered; suite=%s; shard=%d/%d)\n" \
  "$passed" "$failed" "$selected" "$eligible" "$discovered" "$test_suite" \
  "$((test_shard_index + 1))" "$test_shard_total"
(( selected > 0 && failed == 0 ))
