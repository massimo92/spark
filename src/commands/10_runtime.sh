# Based on spark by Massimo Angelini - https://github.com/massimo92/spark
# --- Commands ---

cmd_run_help() {
  cat <<EOF

  ${BOLD}Usage:${NC} spark run <model|alias|bundle> [flags]

  ${BOLD}Flags:${NC}
    --mem <float>          Force GPU memory fraction (0.0-1.0); bypasses auto-sizing.
    --no-mem-limit         Do not set a cgroup memory cap for unified-memory backends.
    --max-len <int>        Force context length; affects KV cache memory.
    --kv-cache-dtype <dt>  KV cache dtype: auto, bfloat16, or fp8.
    --max-num-seqs <int>   Max concurrent requests; higher uses more memory.
    --mtp                  Enable MTP speculative decoding when supported.
    --no-mtp               Disable MTP speculative decoding.
    --main                 Publish a ready server as LiteLLM main; otherwise replace with rollback.
    --enforce-eager        Disable CUDA graphs; lower startup peak, slower inference.
    --no-enforce-eager     Force CUDA graphs on.
    --port <int>           Direct model API port; default auto-selects from 8000.
    --no-tools             Disable tool calling (on by default when supported).
    --tools                Require tool calling; fail if no tool-call parser is known.
    --text-only            Disable vision input for multimodal models.
    --no-reasoning         Disable reasoning parser.
    --no-pull              Fail if model is missing; do not offer download.
    --dry-run              Print memory plan and Docker command; do not run.
    --explain              Explain the dry-run plan; implies --dry-run.
    --no-wait              Start container and return without health supervision.
    --tail                 Follow logs after launch.
    --name <name>          Instance name; run the same model several times at once.
    --force                Replace the running instance with the same name.
    --regen-profile        Recompute cached model memory profile.
    -- <vLLM args...>      Forward all remaining arguments to vLLM unchanged.

  ${BOLD}Capabilities:${NC} tool calling, vision and reasoning are on by default
  when the model supports them (tools need a known tool-call parser; otherwise
  Spark launches without tools and says so). Disable them with --no-tools,
  --text-only, or --no-reasoning. Bundles keep their declared vLLM arguments.

  ${BOLD}Instances:${NC} one model can run as several instances. The name is
  --name, else the alias name (spark run <alias>), else generated from the
  naming flags given on the command line: <slug>[-kv8][-c<N>][-<ctx>k][-<method><K>]
  from --kv-cache-dtype fp8, --max-num-seqs, --max-len, and --speculative-config
  (or --mtp). Without them it is the model's default instance (e.g. qwen3.5-9b).
    spark run Qwen/Qwen3.5-9B                     -> qwen3.5-9b      vllm/Qwen/Qwen3.5-9B
    spark run Qwen/Qwen3.5-9B --max-len 16384     -> qwen3.5-9b-16k  vllm/qwen3.5-9b-16k
  The default instance keeps the route vllm/<model>; other instances use
  vllm/<instance>. Only an instance with the same name collides; --force
  replaces just that one. Stop or follow one with: spark stop|logs <instance>.

  Unknown flags after the model are also forwarded to vLLM unchanged. Spark
  applies its defaults first, then forwarded arguments, so vLLM owns validation
  and newly added vLLM flags work without a Spark release.

  Aliases accept any other flag for one run only: Spark settings (--mem,
  --max-len, --max-num-seqs, --kv-cache-dtype, --enforce-eager) or any vLLM
  argument, e.g. --kv-cache-memory-bytes 12G. The saved alias is unchanged;
  save a change with: spark alias set <alias> ... Launch policy flags stay
  fixed (--tools, --no-tools, --text-only, --no-reasoning, --mtp, --no-mtp,
  --no-mem-limit, --regen-profile, --no-pull); change them with alias edit.
  Captured aliases replay their recorded vLLM arguments, tool flags included;
  recapture one to change its tool calling.
  An alias runs as the instance named after it (route vllm/<alias>). When its
  saved port is taken, by another instance or by anything else on this host,
  Spark picks the next free port; an explicit --port still wins.

  Bundles declare their target, drafter, Docker build, defaults, and extra
  flags. Example: spark run qwen38-dflash2-lookup --lookup false
  Decision bundles expose /v1/systemone instead of chat completions.
  Example: spark run clef-flash-nvfp4 (cannot be used with --main).
  The document OCR bundle runs beside the chat model and never as --main:
    spark run paddleocr-vl --name ocr             -> ocr             vllm/ocr

EOF
}

cmd_run() {
  local RUN_REQUESTED_REF="${RUN_REQUESTED_REF:-}"
  local model="" port="" mem="" max_len="" kv_dtype="" tools=auto text_only=0
  local no_reasoning=0 dry_run=0 explain=0 tail_logs=0 force=0 regen=0 no_pull=0 no_mem_limit=0
  local no_wait=0 max_num_seqs="" enforce_eager_flag="auto" mtp_flag="auto" alias_frozen_flags=0
  local publish_main=0 vllm_speculation_passthrough=0 arg
  local RUN_INSTANCE_NAME="" RUN_PORT_SOFT="${RUN_ALIAS_PORT_SOFT:-0}" port_explicit=0
  local ALIAS_VLLM_ARGS_JSON="" ALIAS_VLLM_IMAGE="" ALIAS_VLLM_IMAGE_ID="" ALIAS_VLLM_ENTRYPOINT="" ALIAS_VLLM_ENV_JSON=""
  local bundle_candidate="" bundle_name="" bundle_path="" bundle_manifest=""
  local BUNDLE_ACTIVE=0 BUNDLE_ACTIVE_NAME="" BUNDLE_ACTIVE_OPTIONS_JSON='{}' BUNDLE_ACTIVE_RUN_ARGS_JSON='[]'
  local BUNDLE_OPTION_VALUES_JSON='{}'
  local BUNDLE_ACTIVE_HASH="" BUNDLE_TARGET_REVISION="" BUNDLE_MODEL_PATH="" BUNDLE_MODEL_LOAD_PATH=""
  local BUNDLE_INITIALIZATION_PENDING=0
  local BUNDLE_ARTIFACT_KEY="" BUNDLE_KV_ESTIMATOR="" BUNDLE_WEIGHTS_GB="" BUNDLE_RUNTIME_OVERHEAD_GB=""
  local BUNDLE_API_KIND=chat BUNDLE_LAUNCHER_JSON='[]'
  local -a alias_override_args=() alias_setting_args=() vllm_passthrough_args=()
  local -a bundle_explicit_run_args=()

  bundle_candidate=$(bundle_detect_run_ref "$@" 2>/dev/null || true)
  if [[ -n "$bundle_candidate" ]] && bundle_resolve "$bundle_candidate"; then
    bundle_name="$bundle_candidate" bundle_path="$BUNDLE_PATH"
    bundle_manifest="${bundle_path}/bundle.json"
    BUNDLE_OPTION_VALUES_JSON=$(bundle_option_defaults_json "$bundle_manifest")
  fi

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --mem)       [[ $# -ge 2 ]] || die "Missing value for --mem"; mem="$2"; alias_setting_args+=(--mem "$2"); bundle_explicit_run_args+=(--mem "$2"); shift 2 ;;
      --no-mem-limit) no_mem_limit=1; alias_frozen_flags=1; bundle_explicit_run_args+=(--no-mem-limit); shift ;;
      --enforce-eager)    enforce_eager_flag=1; alias_setting_args+=(--enforce-eager); bundle_explicit_run_args+=(--enforce-eager); shift ;;
      --no-enforce-eager) enforce_eager_flag=0; alias_setting_args+=(--no-enforce-eager); bundle_explicit_run_args+=(--no-enforce-eager); shift ;;
      --no-wait)   no_wait=1; alias_override_args+=(--no-wait); shift ;;
      --max-num-seqs) [[ $# -ge 2 ]] || die "Missing value for --max-num-seqs"; max_num_seqs="$2"; alias_setting_args+=(--max-num-seqs "$2"); bundle_explicit_run_args+=(--max-num-seqs "$2"); shift 2 ;;
      --max-len)   [[ $# -ge 2 ]] || die "Missing value for --max-len"; max_len="$2"; alias_setting_args+=(--max-len "$2"); bundle_explicit_run_args+=(--max-len "$2"); shift 2 ;;
      --port)      [[ $# -ge 2 ]] || die "Missing value for --port"; port="$2"; port_explicit=1; alias_override_args+=(--port "$2"); bundle_explicit_run_args+=(--port "$2"); shift 2 ;;
      --name)      [[ $# -ge 2 ]] || die "Missing value for --name"
                   is_safe_instance_name "$2" || die "Invalid --name value: $2" "Use 1-64 letters, numbers, dots, underscores, or hyphens."
                   RUN_INSTANCE_NAME="$2"; alias_override_args+=(--name "$2"); shift 2 ;;
      --kv-cache-dtype) [[ $# -ge 2 ]] || die "Missing value for --kv-cache-dtype"; kv_dtype="$2"; alias_setting_args+=(--kv-cache-dtype "$2"); bundle_explicit_run_args+=(--kv-cache-dtype "$2"); shift 2 ;;
      --mtp)       mtp_flag=1; alias_frozen_flags=1; bundle_explicit_run_args+=(--mtp); shift ;;
      --no-mtp)    mtp_flag=0; alias_frozen_flags=1; bundle_explicit_run_args+=(--no-mtp); shift ;;
      --tools)     tools=1; alias_frozen_flags=1; bundle_explicit_run_args+=(--tools); shift ;;
      --no-tools)  tools=0; alias_frozen_flags=1; bundle_explicit_run_args+=(--no-tools); shift ;;
      --text-only) text_only=1; alias_frozen_flags=1; bundle_explicit_run_args+=(--text-only); shift ;;
      --no-reasoning) no_reasoning=1; alias_frozen_flags=1; bundle_explicit_run_args+=(--no-reasoning); shift ;;
      --no-pull)   no_pull=1; alias_frozen_flags=1; shift ;;
      --main)      publish_main=1; alias_override_args+=(--main); shift ;;
      --dry-run)   dry_run=1; alias_override_args+=(--dry-run); shift ;;
      --explain)   explain=1; dry_run=1; alias_override_args+=(--explain); shift ;;
      --tail)      tail_logs=1; alias_override_args+=(--tail); shift ;;
      --force)     force=1; alias_override_args+=(--force); shift ;;
      --regen-profile) regen=1; alias_frozen_flags=1; shift ;;
      --)          shift; vllm_passthrough_args+=("$@"); break ;;
      -h|--help)   cmd_run_help; return 0 ;;
      -*)
        if [[ -n "$bundle_name" ]] && bundle_option_exists_in "$bundle_manifest" "${1#--}"; then
          [[ $# -ge 2 ]] || die "Missing value for $1"
          bundle_set_option_value "$bundle_manifest" "${1#--}" "$2"
          shift 2
        else
          vllm_passthrough_args+=("$1"); shift
        fi ;;
      *)           if [[ -z "$model" ]]; then model="$1"; else vllm_passthrough_args+=("$1"); fi; shift ;;
    esac
  done

  [[ -z "$model" ]] && die "No model specified" "Usage: spark run <model> [flags]"
  [[ -n "$RUN_REQUESTED_REF" ]] || RUN_REQUESTED_REF="$model"
  if [[ ${#vllm_passthrough_args[@]} -gt 0 ]]; then
    for arg in "${vllm_passthrough_args[@]}"; do
      case "${arg%%=*}" in
        --speculative-config|-sc|--spec-method|--spec-model|--spec-tokens)
          vllm_speculation_passthrough=1
          [[ -n "$bundle_name" ]] || mtp_flag=1
          ;;
      esac
    done
  fi
  # Instance name: --name wins; aliases pass their own name; otherwise it is
  # generated from the naming flags given on this command line only.
  local name_kv name_seqs name_ctx name_spec=""
  name_kv=$(run_passthrough_value --kv-cache-dtype); name_kv="${name_kv:-$kv_dtype}"
  name_seqs=$(run_passthrough_value --max-num-seqs); name_seqs="${name_seqs:-$max_num_seqs}"
  name_ctx=$(run_passthrough_value --max-model-len); name_ctx="${name_ctx:-$max_len}"
  name_spec=$(run_passthrough_value --speculative-config)
  [[ -n "$name_spec" ]] || name_spec=$(run_passthrough_value -sc)
  if [[ -n "$name_spec" ]]; then
    name_spec=$(instance_spec_label "$name_spec")
  elif [[ "$vllm_speculation_passthrough" == "1" ]]; then
    name_spec=spec
  elif [[ "$mtp_flag" == "1" ]]; then
    name_spec=mtp
    [[ -z "${SPARK_MTP_SPECULATIVE_CONFIG:-}" ]] || name_spec=$(instance_spec_label "$SPARK_MTP_SPECULATIVE_CONFIG")
  fi
  [[ -n "$(run_passthrough_value --port)" ]] && port_explicit=1
  if [[ "$publish_main" == "1" ]]; then
    die_if_ocr_main "$model" "$RUN_INSTANCE_NAME"
    [[ "$dry_run" == "0" ]] || die "Cannot combine --main with --dry-run/--explain"
    [[ "$no_wait" == "0" ]] || die "Cannot combine --main with --no-wait"
    [[ "$tail_logs" == "0" ]] || die "Cannot combine --main with --tail"
    local gateway_config
    gateway_config=$(gateway_load_config)
    [[ "$gateway_config" != "{}" && "$(printf '%s\n' "$gateway_config" | jq -r '.enabled // false')" == "true" ]] || \
      die "Cannot use --main: LiteLLM gateway is not configured" "Run 'spark setup' first"
  fi
  if [[ "${SPARK_ALIAS_BYPASS:-0}" != "1" ]] && alias_exists "$model"; then
    [[ "$alias_frozen_flags" == "0" ]] || die "Alias launch policy is fixed" \
      "--tools, --no-tools, --text-only, --no-reasoning, --mtp, --no-mtp, --no-mem-limit, --regen-profile, and --no-pull need: spark alias edit ${model}"
    cmd_alias_run "$model" \
      ${alias_setting_args[@]+"${alias_setting_args[@]}"} \
      ${vllm_passthrough_args[@]+"${vllm_passthrough_args[@]}"} \
      ${alias_override_args[@]+"${alias_override_args[@]}"}
    return 0
  fi
  if [[ -n "$bundle_name" ]]; then
    [[ "$model" == "$bundle_name" ]] || die "Only one launch target can be specified"
    [[ "$BACKEND" == "vllm" ]] || die "Bundle '${bundle_name}' requires the vLLM backend"
    [[ "$mtp_flag" == "auto" ]] || die "Bundle speculation is configured by --speculative-config"
    [[ ${#vllm_passthrough_args[@]} -eq 0 ]] || bundle_explicit_run_args+=("${vllm_passthrough_args[@]}")
    bundle_prepare_run "$bundle_name" "$bundle_path"
    if [[ "$dry_run" == "1" && "$BUNDLE_INITIALIZATION_PENDING" == "1" ]]; then
      printf '  Memory budget: %s of total; context: %s; concurrency: %s.\n' "$mem" "$max_len" "$max_num_seqs"
      printf '  Model path after initialization: %s\n' "$BUNDLE_MODEL_LOAD_PATH"
      printf '  Weight/KV capacity cannot be verified until initialization finishes.\n'
      return 0
    fi
    if [[ ${#bundle_explicit_run_args[@]} -gt 0 ]]; then
      BUNDLE_ACTIVE_RUN_ARGS_JSON=$(jq -nc --args '$ARGS.positional' -- "${bundle_explicit_run_args[@]}")
    else
      BUNDLE_ACTIVE_RUN_ARGS_JSON='[]'
    fi
  fi
  validate_model_ref_for_backend "$model"
  if [[ -z "$RUN_INSTANCE_NAME" && "$BACKEND" == "vllm" ]]; then
    RUN_INSTANCE_NAME=$(instance_generated_name "$model" "$name_kv" "$name_seqs" "$name_ctx" "$name_spec")
  fi
  # A port that comes from a bundle default, not this command line, moves to a
  # free one when another instance already uses it.
  [[ -z "$bundle_name" || "$port_explicit" == "1" ]] || RUN_PORT_SOFT=1

  # Pick the engine from the detected hardware (vLLM on NVIDIA, Ollama elsewhere).
  # cmd_run's flag locals are visible to the backend functions via dynamic scoping.
  case "$BACKEND" in
    vllm)
      if [[ "$publish_main" == "1" ]]; then
        run_main_replacement_vllm "$model"
      else
        run_backend_vllm
      fi
      ;;
    ollama)
      [[ ${#vllm_passthrough_args[@]} -eq 0 ]] \
        || die "vLLM arguments cannot be used with the Ollama backend"
      if [[ "$publish_main" == "1" ]]; then
        SPARK_SKIP_GATEWAY_REFRESH=1 run_backend_ollama
        run_publish_main "$model"
      else
        run_backend_ollama
      fi
      ;;
    *)      die "Unknown backend: $BACKEND" "Set SPARK_BACKEND to 'vllm' or 'ollama'" ;;
  esac
}

# Last value of a flag in cmd_run's forwarded vLLM arguments (`--f v` or `--f=v`).
run_passthrough_value() {
  local flag="$1" value="" previous="" arg
  [[ ${#vllm_passthrough_args[@]} -gt 0 ]] || return 0
  for arg in "${vllm_passthrough_args[@]}"; do
    if [[ "$previous" == "$flag" ]]; then value="$arg"
    elif [[ "$arg" == "${flag}="* ]]; then value="${arg#*=}"
    fi
    previous="$arg"
  done
  printf '%s' "$value"
}

# Refuse the OCR as LiteLLM main before anything is stopped, built or launched.
die_if_ocr_main() {
  local ref
  for ref in "$@"; do
    ! main_target_is_ocr "$BACKEND" "$ref" \
      || die "OCR models cannot be the chat main model" "Launch without --main; clients use its own LiteLLM route."
  done
}

confirm_rollback_main() {
  local answer=""
  printf "  Rollback previous main model? [Y/n] "
  read -r answer || true
  [[ -z "$answer" || "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

rollback_main_vllm() {
  local definition="$1" model="$2" old_config="$3" gateway_was_running="$4" instance="${5:-}"
  local -a name_args=()
  # Restoring the model matters more than its old port, which may be taken now.
  local RUN_ALIAS_PORT_SOFT=1
  [[ -z "$instance" ]] || name_args=(--name "$instance")

  if is_interactive; then
    confirm_rollback_main || {
      warn "Rollback declined; previous main model '${model}' remains stopped"
      return 1
    }
  else
    warn "Non-interactive run: rolling back the previous main model automatically"
  fi

  if ! (if [[ "$(jq -r '.kind' <<<"$definition")" == "bundle" ]]; then
      SPARK_SKIP_GATEWAY_REFRESH=1 run_bundle_alias_definition "$definition" --force ${name_args[@]+"${name_args[@]}"}
    else
      SPARK_SKIP_GATEWAY_REFRESH=1 run_captured_vllm_definition "$definition" "main rollback" --force ${name_args[@]+"${name_args[@]}"}
    fi); then
    err "Rollback failed: could not restart previous main model '${model}'"
    return 1
  fi

  gateway_save_config "$old_config"
  if [[ "$gateway_was_running" == "1" ]] && ! gateway_restart; then
    err "Rollback incomplete: previous model restarted but LiteLLM could not be restarted"
    return 1
  fi
  info "Rolled back LiteLLM main to vllm/$(instance_route_name "$model" "$instance")"
  return 0
}

run_main_replacement_vllm() {
  local target_model="$1" config old_config old_provider old_model
  local old_name="" old_definition="" old_row="" old_instance="" old_served="" gateway_was_running=0
  local target_instance target_route

  target_instance="${RUN_INSTANCE_NAME:-}"
  [[ -n "$target_instance" ]] || target_instance=$(default_instance_name "$target_model")
  target_route=$(instance_route_name "$target_model" "$target_instance")
  die_if_ocr_main "$target_model" "$target_route"

  config=$(gateway_load_config)
  old_config="$config"
  old_provider=$(jq -r '.main.provider // empty' <<<"$config" 2>/dev/null || true)
  old_model=$(jq -r '.main.model // empty' <<<"$config" 2>/dev/null || true)
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^${GATEWAY_CONTAINER}$"; then
    gateway_was_running=1
  fi

  # Publishing a target that already serves needs no replacement or memory
  # allocation. It is also safe when the previous route names a stopped server.
  if [[ "${force:-0}" != "1" ]]; then
    local row port
    row=$(list_managed_containers | awk -F '\t' -v r="$target_route" '$8 == r { print; exit }')
    port=$(cut -f3 <<<"$row")
    if [[ -n "$row" && "$port" =~ ^[0-9]+$ ]] && model_api_ready "$port"; then
      run_publish_main "$target_route"
      return 0
    fi
  fi

  # A vLLM main target is replaceable only when it maps to a live, managed
  # container. Refuse to stop anything when the route is stale or unmanaged.
  # A main left on the OCR is only overwritten: the OCR keeps running.
  if [[ "$old_provider" == "vllm" && -n "$old_model" ]] && ! main_target_is_ocr vllm "$old_model"; then
    old_row=$(main_ref_row "$old_model" || true)
    old_name=$(cut -f1 <<<"$old_row")
    old_served=$(cut -f2 <<<"$old_row")
    old_instance=$(cut -f7 <<<"$old_row")
    [[ -n "$old_name" ]] || die "Cannot replace LiteLLM main safely" \
      "Current main vllm/${old_model} has no live managed container"

    if [[ "$(cut -f8 <<<"$old_row")" == "$target_route" && "${force:-0}" != "1" ]]; then
      run_publish_main "$target_route"
      return 0
    fi

    old_definition=$(alias_capture_definition "$old_name" "$old_served") || \
      die "Cannot capture the current main model before stopping it"
    info "Stopping current LiteLLM main '${old_model}' before checking capacity for '${target_route}'"
    SPARK_SKIP_GATEWAY_REFRESH=1 stop_one_container "$old_name" || \
      die "Could not stop current main model '${old_model}'"
  fi

  if [[ -z "$old_definition" ]]; then
    SPARK_SKIP_GATEWAY_REFRESH=1 run_backend_vllm
    run_publish_main "$target_route"
    return 0
  fi

  # Run in a subshell because backend failures call die/exit. This lets the
  # parent restore the captured launch without losing the original shell.
  if (SPARK_SKIP_GATEWAY_REFRESH=1 run_backend_vllm && run_publish_main "$target_route"); then
    return 0
  fi

  if rollback_main_vllm "$old_definition" "$old_served" "$old_config" "$gateway_was_running" "$old_instance"; then
    die "Could not replace LiteLLM main with ${target_route}" \
      "The previous main model was restored."
  fi
  die "Could not replace LiteLLM main with ${target_route}" \
    "The previous main model is unavailable; start it with: spark run ${old_served}${old_instance:+ --name ${old_instance}} --main"
}

# Publish a running server as LiteLLM main. vLLM targets are route names:
# the model id of a default instance, or an instance name.
run_publish_main() {
  local model="$1" config old_config port name row

  die_if_ocr_main "$model"
  config=$(gateway_load_config)
  old_config="$config"

  if [[ "$BACKEND" == "vllm" ]]; then
    row=$(main_ref_row "$model" || true)
    name=$(cut -f1 <<<"$row")
    port=$(cut -f3 <<<"$row")
    [[ -z "$name" || "$(model_api_kind "$name")" != systemone ]] || die "System One models cannot be the chat main model"
    [[ -n "$row" ]] && model=$(cut -f8 <<<"$row")
    [[ "$port" =~ ^[0-9]+$ ]] && model_api_ready "$port" || \
      die "Cannot publish ${model} as main: model API is not ready"
  fi

  gateway_set_main_model "$BACKEND" "$model" || \
    die "Could not update LiteLLM main to ${model}"

  if ! gateway_sync || ! gateway_model_routed "$BACKEND" "$model" || ! gateway_route_smoke "$BACKEND" "$model"; then
    gateway_save_config "$old_config"
    gateway_sync >/dev/null 2>&1 || true
    die "Could not publish ${model} as LiteLLM main; previous selection restored"
  fi
  info "LiteLLM main now targets ${BACKEND}/${model}"
}

# --- Launch aliases ---

is_safe_alias_name() {
  [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

alias_init_store() {
  mkdir -p "$SPARK_CONFIG_DIR" || die "Cannot create ${SPARK_CONFIG_DIR}"
  chmod 700 "$SPARK_CONFIG_DIR" 2>/dev/null || true
  if [[ ! -f "$ALIASES_FILE" ]]; then
    printf '{}\n' > "$ALIASES_FILE" || die "Cannot write ${ALIASES_FILE}"
  fi
  chmod 600 "$ALIASES_FILE" || die "Cannot secure ${ALIASES_FILE}"
  jq -e 'type == "object"' "$ALIASES_FILE" >/dev/null 2>&1 \
    || die "Invalid alias store: ${ALIASES_FILE}" "Restore it from ${ALIASES_BACKUP_FILE} or fix its JSON."
}

alias_write_file() {
  local file="$1" contents="$2" tmp
  tmp=$(mktemp "${file}.tmp.XXXXXX") || die "Cannot create temporary alias file"
  printf '%s\n' "$contents" > "$tmp" || { rm -f "$tmp"; die "Cannot write alias file"; }
  chmod 600 "$tmp" || { rm -f "$tmp"; die "Cannot secure alias file"; }
  mv "$tmp" "$file" || { rm -f "$tmp"; die "Cannot replace alias file"; }
}

alias_exists() {
  is_safe_alias_name "$1" || return 1
  [[ -f "$ALIASES_FILE" ]] || return 1
  jq -e --arg name "$1" '.[$name] != null' "$ALIASES_FILE" >/dev/null 2>&1
}

alias_definition() {
  alias_init_store
  jq -ce --arg name "$1" '.[$name] // empty' "$ALIASES_FILE"
}

alias_save_definition() {
  local name="$1" definition="$2" force="${3:-0}" current updated backup
  is_safe_alias_name "$name" || die "Invalid alias: ${name}" "Use 1-64 letters, numbers, dots, underscores, or hyphens."
  bundle_exists "$name" && die "Alias '${name}' conflicts with a bundle" "Choose a different alias name."
  alias_validate_definition "$definition" || die "Invalid or unsafe alias definition"
  alias_init_store
  current=$(jq -ce --arg name "$name" '.[$name] // empty' "$ALIASES_FILE" 2>/dev/null || true)
  if [[ -n "$current" && "$force" != "1" ]]; then
    die "Alias '${name}' already exists" "Use --force to replace it, or spark alias edit ${name}."
  fi
  if [[ -n "$current" ]]; then
    if [[ -f "$ALIASES_BACKUP_FILE" ]]; then
      backup=$(jq -c --arg name "$name" --argjson value "$current" '.[$name] = $value' "$ALIASES_BACKUP_FILE") \
        || die "Invalid alias backup: ${ALIASES_BACKUP_FILE}"
    else
      backup=$(jq -nc --arg name "$name" --argjson value "$current" '{($name): $value}')
    fi
    alias_write_file "$ALIASES_BACKUP_FILE" "$backup"
  fi
  updated=$(jq -c --arg name "$name" --argjson value "$definition" '.[$name] = $value' "$ALIASES_FILE") \
    || die "Cannot update aliases"
  alias_write_file "$ALIASES_FILE" "$updated"
}

alias_vllm_value() {
  local args="$1" flag="$2"
  jq -r --arg flag "$flag" '
    . as $args | range(0; length - 1) as $i | select($args[$i] == $flag) | $args[$i + 1]
  ' <<<"$args" | tail -1
}

alias_vllm_has() {
  jq -e --arg flag "$2" 'index($flag) != null' <<<"$1" >/dev/null
}


alias_vllm_set_value_json() {
  local args="$1" flag="$2" value="$3"
  jq -ce --arg flag "$flag" --arg value "$value" '
    . as $args
    | reduce range(0; $args | length) as $i
        ({out: [], skip: false};
          if .skip then .skip = false
          elif $args[$i] == $flag then .skip = true
          elif ($args[$i] | startswith($flag + "=")) then .
          else .out += [$args[$i]]
          end)
    | .out + [$flag, $value]
  ' <<<"$args"
}

# Alias launch arguments can be replaced persistently (`spark alias set`) or for
# one launch (`spark run <alias> --kv-cache-memory-bytes 12G`). Spark settings
# and any vLLM argument are accepted; the helpers below define the exceptions.

# Launch policy flags that Spark expands into several vLLM arguments. Aliases
# keep them fixed; recreate the alias with `spark alias edit` to change them.
alias_policy_flag() {
  case "$1" in
    --tools|--no-tools|--text-only|--no-reasoning|--mtp|--no-mtp|--no-mem-limit|--regen-profile|--no-pull) return 0 ;;
    *) return 1 ;;
  esac
}

# Flags that only affect one launch; aliases never store them.
alias_run_only_flag() {
  case "$1" in
    --dry-run|--explain|--force|--tail|--no-wait|--main) return 0 ;;
    *) return 1 ;;
  esac
}

# vLLM flags that carry secrets or read external files; aliases never store them.
alias_forbidden_flag() {
  case "$1" in
    --api-key|--hf-token|--config|--ssl-keyfile|--ssl-keyfile-password) return 0 ;;
    *) return 1 ;;
  esac
}

# The flag an alias stores for a requested one. Captured launches keep vLLM
# names; guided and bundle aliases keep Spark's names for the settings Spark
# sizes memory with, so its launch plan stays accurate.
alias_stored_flag() {
  local kind="$1" flag="$2"
  if [[ "$kind" == "captured-vllm" ]]; then
    case "$flag" in
      --mem) flag=--gpu-memory-utilization ;;
      --max-len) flag=--max-model-len ;;
      --no-enforce-eager) flag=--enforce-eager ;;
    esac
  else
    case "$flag" in
      --gpu-memory-utilization) flag=--mem ;;
      --max-model-len) flag=--max-len ;;
    esac
  fi
  printf '%s\n' "$flag"
}

alias_setting_requires_value() {
  case "$1" in
    --mem|--gpu-memory-utilization|--max-len|--max-model-len|--max-num-seqs|--kv-cache-dtype|--port) return 0 ;;
    *) return 1 ;;
  esac
}

# Spark validates the settings it plans memory with; vLLM validates the rest.
alias_validate_setting() {
  local flag="$1" value="$2"
  case "$flag" in
    --mem|--gpu-memory-utilization)
      [[ "$value" =~ ^(0?[.][0-9]+|1([.]0+)?)$ ]] \
        && awk -v v="$value" 'BEGIN { exit !(v > 0 && v <= 1) }' \
        || die "Invalid value for ${flag}: ${value}" "Use a GPU memory fraction greater than 0 and at most 1."
      ;;
    --max-len|--max-model-len|--max-num-seqs|--port)
      [[ "$value" =~ ^[1-9][0-9]*$ ]] || die "Invalid value for ${flag}: ${value}" "Use a positive integer."
      ;;
    --kv-cache-dtype)
      case "$value" in
        auto|bfloat16|fp8) ;;
        *) die "Invalid value for --kv-cache-dtype: ${value}" "Use auto, bfloat16, or fp8." ;;
      esac
      ;;
  esac
}

# Print the state of one flag in an args array: nothing when absent, "on" for
# a bare switch, or "=<value>" for `--flag value` and `--flag=value`. A token
# after the flag that is not itself a flag is that flag's value.
alias_args_flag_state() {
  jq -r --arg flag "$2" '
    . as $args
    | [range(0; length) as $i
        | if $args[$i] == $flag then
            (if $i + 1 < ($args | length) and ($args[$i + 1] | startswith("--") | not)
             then "=" + $args[$i + 1] else "on" end)
          elif ($args[$i] | startswith($flag + "=")) then "=" + ($args[$i] | ltrimstr($flag + "="))
          else empty end]
    | last // empty
  ' <<<"$1"
}

# Print an args array without one flag and its value, in either form.
alias_args_remove_json() {
  jq -c --arg flag "$2" '
    . as $args
    | reduce range(0; length) as $i ({out: [], skip: false};
        if .skip then .skip = false
        elif $args[$i] == $flag then
          .skip = ($i + 1 < ($args | length) and ($args[$i + 1] | startswith("--") | not))
        elif ($args[$i] | startswith($flag + "=")) then .
        else .out += [$args[$i]] end)
    | .out
  ' <<<"$1"
}

# `--no-foo` and `--foo` are one boolean; setting one removes the other.
alias_opposite_switch() {
  case "$1" in
    --no-*) printf -- '--%s\n' "${1#--no-}" ;;
    *)      printf -- '--no-%s\n' "${1#--}" ;;
  esac
}

# Print the flags a list of alias arguments touches, in order.
alias_settings_flags() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --*=*)   printf '%s\n' "${1%%=*}"; shift ;;
      --*)
        printf '%s\n' "$1"; shift
        if [[ $# -gt 0 && "$1" != --* ]]; then shift; fi
        ;;
      *)       shift ;;
    esac
  done
  return 0
}

# Print a definition with launch arguments replaced or added (`--flag value`,
# `--flag=value`, `--switch`). Guided and bundle
# aliases keep them in run_args, which Spark forwards to vLLM when it does not
# own the flag; captured launches keep the exact vLLM command in vllm_args.
alias_apply_settings() {
  local definition="$1" kind key args flag value has_value target state
  shift
  kind=$(jq -r '.kind' <<<"$definition")
  case "$kind" in
    guided|bundle) key="run_args" ;;
    captured-vllm) key="vllm_args" ;;
    *) die "Alias kind '${kind}' does not support argument changes" ;;
  esac
  args=$(jq -c --arg key "$key" '.[$key] // []' <<<"$definition")
  while [[ $# -gt 0 ]]; do
    has_value=0 value=""
    case "$1" in
      --*=*) flag="${1%%=*}"; value="${1#*=}"; has_value=1; shift ;;
      --*)
        flag="$1"; shift
        if [[ $# -gt 0 && "$1" != --* ]]; then value="$1"; has_value=1; shift; fi
        ;;
      *) die "Unexpected argument: $1" "Pass arguments as --flag value, --flag=value, or --flag" ;;
    esac
    if alias_run_only_flag "$flag" || [[ "$flag" == "--name" ]]; then
      die "${flag} only applies to one launch" "Use it with: spark run <alias> ${flag}"
    fi
    if alias_policy_flag "$flag"; then
      die "${flag} is fixed by the alias" "Recreate the alias with: spark alias edit <alias>"
    fi
    target=$(alias_stored_flag "$kind" "$flag")
    if alias_forbidden_flag "$target"; then
      die "${flag} cannot be used with an alias" "Aliases never store or replay secrets or external config files."
    fi
    if alias_setting_requires_value "$target"; then
      [[ "$has_value" == "1" ]] || die "Missing value for ${flag}"
      alias_validate_setting "$target" "$value"
    fi
    # A captured launch runs vLLM directly, where CUDA graphs are the default.
    if [[ "$kind" == "captured-vllm" && "$flag" == "--no-enforce-eager" ]]; then
      [[ "$has_value" == "0" ]] || die "--no-enforce-eager takes no value"
      args=$(alias_args_remove_json "$args" "$target")
      continue
    fi
    state=$(alias_args_flag_state "$args" "$target")
    # An unchanged argument keeps its position, so re-applying it is a no-op.
    if [[ "$has_value" == "1" && "$state" == "=${value}" ]] || [[ "$has_value" == "0" && "$state" == "on" ]]; then
      continue
    fi
    [[ "$has_value" == "1" ]] || args=$(alias_args_remove_json "$args" "$(alias_opposite_switch "$target")")
    args=$(alias_args_remove_json "$args" "$target")
    if [[ "$has_value" == "1" ]]; then
      args=$(jq -c --arg flag "$target" --arg value "$value" '. + [$flag, $value]' <<<"$args")
    else
      args=$(jq -c --arg flag "$target" '. + [$flag]' <<<"$args")
    fi
  done
  jq -c --arg key "$key" --argjson args "$args" '.[$key] = $args' <<<"$definition"
}

# Print how an alias stores one flag, for change summaries.
alias_setting_display() {
  local definition="$1" flag="$2" kind key state
  kind=$(jq -r '.kind' <<<"$definition")
  [[ "$kind" == "captured-vllm" ]] && key="vllm_args" || key="run_args"
  state=$(alias_args_flag_state "$(jq -c --arg key "$key" '.[$key] // []' <<<"$definition")" \
    "$(alias_stored_flag "$kind" "$flag")")
  case "$state" in
    "") printf 'default\n' ;;
    on) printf 'on\n' ;;
    *)  printf '%s\n' "${state#=}" ;;
  esac
}

is_safe_container_image_ref() {
  local ref="${1:-}"
  [[ -n "$ref" && ${#ref} -le 255 && "$ref" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@+-]*$ ]]
}

alias_env_allowed() {
  case "${1:-}" in
    VLLM_MARLIN_USE_ATOMIC_ADD) [[ "${2:-}" =~ ^[01]$ ]] ;;
    *) return 1 ;;
  esac
}

alias_validate_definition() {
  local definition="$1" kind backend model image image_id key value arg flag
  jq -e '
    type == "object"
    and (.kind | type == "string")
    and (.backend | type == "string")
    and (.model | type == "string" and length > 0)
  ' >/dev/null <<<"$definition" || return 1

  kind=$(jq -r '.kind' <<<"$definition")
  backend=$(jq -r '.backend' <<<"$definition")
  model=$(jq -r '.model' <<<"$definition")
  case "$kind" in
    guided)
      jq -e '
        (.backend == "vllm" or .backend == "ollama")
        and (.run_args | type == "array" and all(.[]; type == "string"))
        and (.run_args | all(.[]; ([explode[] | select(. < 32 or . == 127)] | length) == 0))
      ' >/dev/null <<<"$definition" || return 1
      case "$backend" in
        vllm) is_safe_model_ref "$model" || return 1 ;;
        ollama) is_ollama_ref "$model" || return 1 ;;
      esac
      ;;
    captured-vllm)
      jq -e '
        .backend == "vllm"
        and (.vllm_args | type == "array" and length >= 3 and all(.[]; type == "string"))
        and (.vllm_args | all(.[]; ([explode[] | select(. < 32 or . == 127)] | length) == 0))
        and .vllm_args[0] == "vllm"
        and .vllm_args[1] == "serve"
        and .vllm_args[2] == .model
        and ((.image // null) == null or (.image | type == "string" and length > 0))
        and ((.image_id // null) == null or (.image_id | type == "string" and length > 0))
        and ((has("vllm_entrypoint") | not) or (.vllm_entrypoint | type == "boolean"))
        and ((.env // {}) | type == "object" and all(to_entries[]; (.value | type == "string") and ([.value | explode[] | select(. < 32 or . == 127)] | length) == 0))
      ' >/dev/null <<<"$definition" || return 1
      is_safe_model_ref "$model" || return 1
      image=$(jq -r '.image // empty' <<<"$definition")
      [[ -z "$image" ]] || is_safe_container_image_ref "$image" || return 1
      image_id=$(jq -r '.image_id // empty' <<<"$definition")
      [[ -z "$image_id" || "$image_id" =~ ^sha256:[a-fA-F0-9]{64}$ ]] || return 1
      while IFS=$'\t' read -r key value; do
        alias_env_allowed "$key" "$value" || return 1
      done < <(jq -r '(.env // {}) | to_entries[] | [.key, .value] | @tsv' <<<"$definition")
      while IFS= read -r arg; do
        flag="${arg%%=*}"
        if alias_forbidden_flag "$flag"; then return 1; fi
      done < <(jq -r '.vllm_args[]' <<<"$definition")
      ;;
    bundle)
      jq -e '
        .backend == "vllm"
        and (.bundle | type == "string" and test("^[a-z0-9][a-z0-9._-]{0,63}$"))
        and (.run_args | type == "array" and all(.[]; type == "string"))
        and (.run_args | all(.[]; ([explode[] | select(. < 32 or . == 127)] | length) == 0))
        and ((.options // {}) | type == "object")
        and ((.bundle_hash // null) == null or (.bundle_hash | type == "string" and test("^[a-f0-9]{64}$")))
        and ((.image_id // null) == null or (.image_id | type == "string" and test("^sha256:[a-f0-9]{64}$")))
      ' >/dev/null <<<"$definition" || return 1
      is_safe_model_ref "$model" || return 1
      ;;
    *) return 1 ;;
  esac
}

alias_prompt_value() {
  local prompt="$1" value=""
  printf '  %s: ' "$prompt" >&2
  read -r value || value=""
  printf '%s\n' "$value"
}

alias_prompt_yes() {
  local answer
  answer=$(alias_prompt_value "$1 [y/N]")
  [[ "$answer" =~ ^[Yy] ]]
}

alias_choose_model() {
  local choice="" i
  bundle_collect
  if [[ ${#BUNDLE_LIST_NAMES[@]} -gt 0 ]]; then
    printf '  Bundles:\n' >&2
    for i in "${!BUNDLE_LIST_NAMES[@]}"; do
      printf '    b%d) %s\n' "$((i + 1))" "${BUNDLE_LIST_NAMES[$i]}" >&2
    done
  fi
  if [[ "$BACKEND" == "vllm" ]]; then
    collect_downloaded_models
    if [[ ${#MODEL_LIST_MODELS[@]} -gt 0 ]]; then
      printf '  Local models:\n' >&2
      for i in "${!MODEL_LIST_MODELS[@]}"; do printf '    %d) %s\n' "$((i + 1))" "${MODEL_LIST_MODELS[$i]}" >&2; done
    fi
  elif command -v ollama >/dev/null 2>&1; then
    printf '  Local models:\n' >&2
    ollama list 2>/dev/null | awk 'NR>1 {printf "    %s\n", $1}' >&2 || true
  fi
  choice=$(alias_prompt_value "Bundle (b<number>) or model (number/reference)")
  if [[ "$choice" =~ ^b([0-9]+)$ ]] && [[ "${BASH_REMATCH[1]}" -ge 1 && "${BASH_REMATCH[1]}" -le ${#BUNDLE_LIST_NAMES[@]} ]]; then
    printf '%s\n' "${BUNDLE_LIST_NAMES[$((BASH_REMATCH[1] - 1))]}"
  elif [[ "$choice" =~ ^[0-9]+$ && "$BACKEND" == "vllm" ]] \
      && [[ "$choice" -ge 1 && "$choice" -le ${#MODEL_LIST_MODELS[@]} ]]; then
    printf '%s\n' "${MODEL_LIST_MODELS[$((choice - 1))]}"
  else
    printf '%s\n' "$choice"
  fi
}

alias_bundle_guided_definition() {
  local bundle="$1" manifest model mem max_len kv seqs eager port key type default value args_json options_json definition
  local -a args=()
  bundle_resolve "$bundle" || die "Bundle '${bundle}' does not exist"
  manifest="${BUNDLE_PATH}/bundle.json"
  model=$(jq -r '.defaults.target_model.id' "$manifest")
  BUNDLE_OPTION_VALUES_JSON=$(bundle_option_defaults_json "$manifest")

  mem=$(alias_prompt_value "GPU memory fraction (blank = bundle default)")
  [[ -z "$mem" ]] || args+=(--mem "$mem")
  alias_prompt_yes "Disable cgroup memory limit" && args+=(--no-mem-limit)
  max_len=$(alias_prompt_value "Max context length (blank = bundle default)")
  [[ -z "$max_len" ]] || args+=(--max-len "$max_len")
  kv=$(alias_prompt_value "KV cache dtype: auto/bfloat16/fp8 (blank = bundle default)")
  [[ -z "$kv" ]] || args+=(--kv-cache-dtype "$kv")
  seqs=$(alias_prompt_value "Max concurrent sequences (blank = bundle default)")
  [[ -z "$seqs" ]] || args+=(--max-num-seqs "$seqs")
  eager=$(alias_prompt_value "CUDA graphs: default/on/off")
  [[ "$eager" != "off" ]] || args+=(--enforce-eager)
  [[ "$eager" != "on" ]] || args+=(--no-enforce-eager)
  port=$(alias_prompt_value "Model API port (blank = bundle default)")
  [[ -z "$port" ]] || args+=(--port "$port")
  alias_prompt_yes "Disable reasoning parser" && args+=(--no-reasoning)

  while IFS=$'\t' read -r -u 3 key type default; do
    value=$(alias_prompt_value "--${key} ${type} (blank = ${default})")
    if [[ -n "$value" ]]; then
      bundle_set_option_value "$manifest" "$key" "$value"
    fi
  done 3< <(jq -r '(.options // {}) | to_entries[] | [.key, .value.type, (.value.default|tostring)] | @tsv' "$manifest")

  if [[ ${#args[@]} -gt 0 ]]; then
    args_json=$(jq -nc --args '$ARGS.positional' -- "${args[@]}")
  else
    args_json='[]'
  fi
  options_json="$BUNDLE_OPTION_VALUES_JSON"
  definition=$(jq -nc --arg model "$model" --arg bundle "$bundle" \
    --argjson args "$args_json" --argjson options "$options_json" \
    '{kind:"bundle",backend:"vllm",model:$model,bundle:$bundle,run_args:$args,options:$options}')
  printf '%s\n' "$definition"
}

alias_guided_definition() {
  local model mem max_len kv seqs mtp eager port args_json definition
  local -a args=()
  is_interactive || die "Alias creation is interactive" "Run it in a terminal."
  model=$(alias_choose_model)
  [[ -n "$model" ]] || die "A model is required"
  if bundle_exists "$model"; then
    alias_bundle_guided_definition "$model"
    return 0
  fi
  validate_model_ref_for_backend "$model"

  mem=$(alias_prompt_value "GPU memory fraction (blank = auto)")
  [[ -z "$mem" ]] || args+=(--mem "$mem")
  alias_prompt_yes "Disable cgroup memory limit" && args+=(--no-mem-limit)
  max_len=$(alias_prompt_value "Max context length (blank = auto)")
  [[ -z "$max_len" ]] || args+=(--max-len "$max_len")
  kv=$(alias_prompt_value "KV cache dtype: auto/bfloat16/fp8 (blank = auto)")
  [[ -z "$kv" || "$kv" == "auto" ]] || args+=(--kv-cache-dtype "$kv")
  seqs=$(alias_prompt_value "Max concurrent sequences (blank = auto)")
  [[ -z "$seqs" ]] || args+=(--max-num-seqs "$seqs")
  mtp=$(alias_prompt_value "MTP: auto/on/off (blank = auto)")
  [[ "$mtp" != "on" ]] || args+=(--mtp)
  [[ "$mtp" != "off" ]] || args+=(--no-mtp)
  eager=$(alias_prompt_value "CUDA graphs: auto/on/off (blank = auto)")
  [[ "$eager" != "on" ]] || args+=(--enforce-eager)
  [[ "$eager" != "off" ]] || args+=(--no-enforce-eager)
  port=$(alias_prompt_value "Model API port (blank = auto)")
  [[ -z "$port" ]] || args+=(--port "$port")
  alias_prompt_yes "Disable tool calling" && args+=(--no-tools)
  alias_prompt_yes "Disable vision input" && args+=(--text-only)
  alias_prompt_yes "Disable reasoning parser" && args+=(--no-reasoning)
  alias_prompt_yes "Do not download a missing model" && args+=(--no-pull)
  alias_prompt_yes "Start without waiting for readiness" && args+=(--no-wait)
  alias_prompt_yes "Replace an already running model" && args+=(--force)
  alias_prompt_yes "Recompute model profile before launch" && args+=(--regen-profile)
  :

  if [[ ${#args[@]} -gt 0 ]]; then
    args_json=$(jq -nc --args '$ARGS.positional' -- "${args[@]}")
  else
    args_json='[]'
  fi
  definition=$(jq -nc --arg backend "$BACKEND" --arg model "$model" --argjson args "$args_json" \
    '{kind:"guided", backend:$backend, model:$model, run_args:$args}')
  printf '%s\n' "$definition"
}


alias_capture_definition() {
  local cname="$1" expected_model="${2:-}" inspect args model image image_id vllm_entrypoint env definition
  local bundle_name bundle_options bundle_run_args
  inspect=$(docker inspect "$cname" 2>/dev/null) || die "Cannot inspect container ${cname}"
  jq -e 'type == "array" and length == 1 and .[0].State.Running == true' >/dev/null <<<"$inspect" \
    || die "Container '${cname}' is not running"

  args=$(jq -ce '
    .[0] as $c
    | ($c.Args // []) as $args
    | ($c.Config.Cmd // []) as $cmd
    | ($c.Config.Entrypoint // []) as $entry
    | if (($c.Path // "") | split("/")[-1]) == "vllm" and $args[0] == "serve" then ["vllm"] + $args
      elif $cmd[0] == "vllm" and $cmd[1] == "serve" then $cmd
      elif $entry[0] == "vllm" and $entry[1] == "serve" then $entry + $cmd
      else error("not a direct vllm serve command")
      end
  ' <<<"$inspect" 2>/dev/null) || args=$(bundle_container_args "$inspect") \
    || die "Container '${cname}' does not run vllm serve or a supported bundle launcher"
  model=$(jq -er '.[2] | select(type == "string" and length > 0)' <<<"$args" 2>/dev/null) \
    || die "Cannot identify the vLLM model in ${cname}"
  local bundle_hash="" load_path="$model"
  bundle_name=$(jq -r '.[0].Config.Labels["spark.bundle.name"] // empty' <<<"$inspect")
  if [[ -n "$bundle_name" ]]; then
    [[ "$(jq -r '.[0].Config.Labels["spark.model.load_path"] // empty' <<<"$inspect")" == "$load_path" || "$load_path" == "$expected_model" ]]       || die "Container model path does not match its load-path label"
    model=$(jq -r '.[0].Config.Labels["spark.model"] // empty' <<<"$inspect")
    [[ -n "$model" ]] || model="$load_path"
    bundle_hash=$(jq -r '.[0].Config.Labels["spark.bundle.hash"] // empty' <<<"$inspect")
  fi
  is_safe_model_ref "$model" || die "Unsafe model reference in ${cname}: ${model}"
  [[ -z "$expected_model" || "$model" == "$expected_model" ]] \
    || die "Container model mismatch" "Label says '${expected_model}', command serves '${model}'."

  bundle_name=$(jq -r '.[0].Config.Labels["spark.bundle.name"] // empty' <<<"$inspect")
  if [[ -n "$bundle_name" ]]; then
    bundle_options=$(jq -r '.[0].Config.Labels["spark.bundle.options"] // "{}"' <<<"$inspect")
    bundle_run_args=$(jq -r '.[0].Config.Labels["spark.bundle.run_args"] // "[]"' <<<"$inspect")
    is_safe_bundle_name "$bundle_name" || die "Container has an invalid Spark bundle label"
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$bundle_options" || die "Container has invalid bundle options"
    jq -e 'type == "array" and all(.[]; type == "string")' >/dev/null 2>&1 <<<"$bundle_run_args" || die "Container has invalid bundle run arguments"
    bundle_run_args=$(bundle_capture_effective_run_args "$bundle_run_args" "$args")
    local SPARK_BUNDLE_PIN="$bundle_hash"
    bundle_resolve "$bundle_name" || die "Bundle '${bundle_name}' for ${cname} is not installed"
    [[ "$(jq -r '.defaults.target_model.id' "${BUNDLE_PATH}/bundle.json")" == "$model" ]] \
      || die "Container bundle target does not match its served model"
    definition=$(jq -nc --arg model "$model" --arg bundle "$bundle_name" \
      --argjson args "$bundle_run_args" --argjson options "$bundle_options" \
      '{kind:"bundle",backend:"vllm",model:$model,bundle:$bundle,run_args:$args,options:$options}')
    if [[ -n "$bundle_hash" ]]; then
      image_id=$(jq -r '.[0].Image' <<<"$inspect")
      definition=$(jq -c --arg hash "$bundle_hash" --arg image "$image_id" '.bundle_hash = $hash | .image_id = $image' <<<"$definition")
    fi
    alias_validate_definition "$definition" || die "Invalid bundle alias captured from ${cname}"
    printf '%s\n' "$definition"
    return 0
  fi

  image=$(jq -er '.[0].Config.Image | select(type == "string" and length > 0)' <<<"$inspect" 2>/dev/null) \
    || die "Cannot identify the container image for ${cname}"
  is_safe_container_image_ref "$image" || die "Unsafe container image reference: ${image}"
  image_id=$(jq -er '.[0].Image | select(type == "string" and test("^sha256:[a-fA-F0-9]{64}$"))' <<<"$inspect" 2>/dev/null) \
    || die "Cannot identify the immutable image ID for ${cname}"
  vllm_entrypoint=$(jq -r '
    (.[0].Config.Entrypoint // []) as $entry
    | (($entry[0] // "") | split("/")[-1]) == "vllm" and $entry[1] == "serve"
  ' <<<"$inspect")
  env=$(jq -c '
    reduce (.[0].Config.Env // [])[] as $entry ({};
      ($entry | index("=")) as $separator
      | if $separator == null then .
        else ($entry[0:$separator]) as $key
        | ($entry[$separator + 1:]) as $value
        | if $key == "VLLM_MARLIN_USE_ATOMIC_ADD" and ($value == "0" or $value == "1")
          then .[$key] = $value else . end
        end
    )
  ' <<<"$inspect") || die "Cannot inspect the container environment for ${cname}"

  definition=$(jq -nc --arg model "$model" --arg image "$image" --arg image_id "$image_id" \
    --argjson vllm_entrypoint "$vllm_entrypoint" --argjson args "$args" --argjson env "$env" '
      {kind:"captured-vllm", backend:"vllm", model:$model, image:$image, image_id:$image_id,
       vllm_entrypoint:$vllm_entrypoint, env:$env, vllm_args:$args}
    ')
  alias_validate_definition "$definition" \
    || die "Unsafe or unsupported vLLM command in ${cname}" "Secret-bearing and external-config flags cannot be captured."
  printf '%s\n' "$definition"
}

# A capture is replayed as-is, so the run must be serving: a container that is restarting, has
# crashed without recovering, or does not answer its model API would save a launch that fails again.
alias_capture_require_serving() {
  local cname="$1" port="$2" instance="$3" st="" restarts=""
  read -r st restarts _ < <(docker inspect -f '{{.State.Status}} {{.RestartCount}}' "$cname" 2>/dev/null || true) || true
  [[ "$restarts" =~ ^[0-9]+$ ]] || restarts=0
  [[ "$st" == "running" ]] || die "Cannot capture '${instance}': container ${cname} is ${st:-not running}" \
    "Only a run that is serving can be captured. Check: spark logs ${instance}"
  [[ "$port" =~ ^[0-9]+$ ]] && model_api_ready "$port" "$(model_api_kind "$cname")" && return 0
  [[ "$restarts" -eq 0 ]] || die "Cannot capture '${instance}': ${cname} is crash-looping (restarted ${restarts}x, model API not ready)" \
    "Replaying it would reproduce the broken launch. Check: spark logs ${instance}"
  die "Cannot capture '${instance}': its model API is not ready${port:+ on port ${port}}" \
    "Wait until 'spark status' shows it ready, or check: spark logs ${instance}"
}

cmd_alias_capture() {
  local name="$1" force="${2:-0}" cname model port need wt kv instance route choice definition
  local -a names=() models=() instances=() ports=()
  while IFS=$'\t' read -r cname model port need wt kv instance route; do
    [[ -n "$cname" && -n "$model" ]] || continue
    names+=("$cname"); models+=("$model"); instances+=("${instance:-$model}"); ports+=("${port:-}")
  done < <(list_managed_containers)
  [[ ${#names[@]} -gt 0 ]] || die "No live Spark vLLM runs to capture"
  printf '  Live runs:\n'
  local i
  for i in "${!names[@]}"; do
    printf '    %d) %s  (%s · %s)\n' "$((i + 1))" "${instances[$i]}" "${models[$i]}" \
      "$(container_config_descriptor "${names[$i]}")"
  done
  choice=$(alias_prompt_value "Run to capture")
  [[ "$choice" =~ ^[0-9]+$ && "$choice" -ge 1 && "$choice" -le ${#names[@]} ]] \
    || die "Choose a run number from the list"
  i=$((choice - 1)); cname="${names[$i]}"; model="${models[$i]}"
  alias_capture_require_serving "$cname" "${ports[$i]}" "${instances[$i]}"
  definition=$(alias_capture_definition "$cname" "$model")
  alias_save_definition "$name" "$definition" "$force"
  info "Captured '${name}' from ${cname}"
}

run_captured_vllm_definition() {
  local definition="$1" label="${2:-captured launch}"
  shift 2 || true
  local -a overrides=("$@")
  local model port mem max_len kv_dtype tools=0 text_only=0 no_reasoning=0 dry_run=0 explain=0 tail_logs=0
  local force=0 regen=0 no_pull=0 no_mem_limit=0 no_wait=0 max_num_seqs="" enforce_eager_flag="0" mtp_flag="auto" publish_main=0
  local ALIAS_VLLM_ARGS_JSON ALIAS_VLLM_IMAGE ALIAS_VLLM_IMAGE_ID ALIAS_VLLM_ENTRYPOINT ALIAS_VLLM_ENV_JSON override_port=""
  # Captured launches replay every flag, so none of them names the instance:
  # it is the default instance of the model unless --name (or an alias) says so.
  # The captured port is a preference; only an explicit --port is a demand.
  local RUN_INSTANCE_NAME="" RUN_PORT_SOFT=1
  # Neither unset (workspace restart) nor those of the launch being rolled back.
  local -a vllm_passthrough_args=()
  local BUNDLE_ACTIVE=0 BUNDLE_ACTIVE_NAME="" BUNDLE_ACTIVE_HASH="" BUNDLE_TARGET_REVISION=""
  local BUNDLE_MODEL_PATH="" BUNDLE_MODEL_LOAD_PATH="" BUNDLE_ARTIFACT_KEY=""
  local BUNDLE_KV_ESTIMATOR="" BUNDLE_WEIGHTS_GB="" BUNDLE_RUNTIME_OVERHEAD_GB=""
  local BUNDLE_API_KIND=chat BUNDLE_LAUNCHER_JSON='[]'

  alias_validate_definition "$definition" || die "${label} has an invalid or unsafe vLLM definition"
  [[ "$(jq -r '.kind' <<<"$definition")" == "captured-vllm" ]] \
    || die "${label} is not a captured vLLM definition"
  [[ "$(jq -r '.backend' <<<"$definition")" == "vllm" ]] \
    || die "${label} does not target vLLM"

  ALIAS_VLLM_ARGS_JSON=$(jq -c '.vllm_args' <<<"$definition")
  ALIAS_VLLM_IMAGE=$(jq -r '.image // empty' <<<"$definition")
  ALIAS_VLLM_IMAGE_ID=$(jq -r '.image_id // empty' <<<"$definition")
  ALIAS_VLLM_ENTRYPOINT=$(jq -r 'if has("vllm_entrypoint") then .vllm_entrypoint else empty end' <<<"$definition")
  ALIAS_VLLM_ENV_JSON=$(jq -c '.env // {}' <<<"$definition")
  [[ -n "$ALIAS_VLLM_IMAGE" ]] || warn "${label} has no captured image; resolving the current vLLM image."
  model=$(jq -r '.model' <<<"$definition")
  mem=$(alias_vllm_value "$ALIAS_VLLM_ARGS_JSON" --gpu-memory-utilization)
  max_len=$(alias_vllm_value "$ALIAS_VLLM_ARGS_JSON" --max-model-len)
  max_num_seqs=$(alias_vllm_value "$ALIAS_VLLM_ARGS_JSON" --max-num-seqs)
  port=$(alias_vllm_value "$ALIAS_VLLM_ARGS_JSON" --port)
  kv_dtype=$(alias_vllm_value "$ALIAS_VLLM_ARGS_JSON" --kv-cache-dtype)
  # An omitted KV flag means vLLM's auto mode. Treat it as explicit here so a
  # restart never asks an interactive question about a launch we are replaying.
  [[ -n "$kv_dtype" ]] || kv_dtype="auto"
  alias_vllm_has "$ALIAS_VLLM_ARGS_JSON" --enforce-eager && enforce_eager_flag=1
  alias_vllm_has "$ALIAS_VLLM_ARGS_JSON" --speculative-config && mtp_flag=1
  alias_vllm_has "$ALIAS_VLLM_ARGS_JSON" --enable-auto-tool-choice && tools=1
  alias_vllm_has "$ALIAS_VLLM_ARGS_JSON" --limit-mm-per-prompt && text_only=1

  set -- "${overrides[@]}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) dry_run=1; shift ;;
      --explain) explain=1; dry_run=1; shift ;;
      --force) force=1; shift ;;
      --port) [[ $# -ge 2 ]] || die "Missing value for --port"; override_port="$2"; RUN_PORT_SOFT=0; shift 2 ;;
      --name)
        [[ $# -ge 2 ]] || die "Missing value for --name"
        is_safe_instance_name "$2" || die "Invalid --name value: $2" "Use 1-64 letters, numbers, dots, underscores, or hyphens."
        RUN_INSTANCE_NAME="$2"; shift 2 ;;
      --tail) tail_logs=1; shift ;;
      --no-wait) no_wait=1; shift ;;
      --main) publish_main=1; shift ;;
      *) die "Unsupported captured-launch override: $1" ;;
    esac
  done
  if [[ -n "$override_port" ]]; then
    port="$override_port"
    ALIAS_VLLM_ARGS_JSON=$(alias_vllm_set_value_json "$ALIAS_VLLM_ARGS_JSON" --port "$port") \
      || die "Captured launch has an invalid --port argument"
  fi
  validate_model_ref_for_backend "$model"
  [[ -n "$RUN_INSTANCE_NAME" ]] || RUN_INSTANCE_NAME=$(default_instance_name "$model")
  if [[ "$publish_main" == "1" ]]; then
    run_main_replacement_vllm "$model"
  else
    run_backend_vllm
  fi
}

run_bundle_alias_definition() {
  local definition="$1" name="bundle launch"
  shift
  local bundle option_key option_value SPARK_ALIAS_BYPASS=1 SPARK_BUNDLE_PIN SPARK_BUNDLE_IMAGE_PIN
  SPARK_BUNDLE_IMAGE_PIN=$(jq -r '.image_id // empty' <<<"$definition")
  SPARK_BUNDLE_PIN=$(jq -r '.bundle_hash // empty' <<<"$definition")
  local -a run_args=()
  bundle=$(jq -r '.bundle' <<<"$definition")
  bundle_resolve "$bundle" || die "Bundle '${bundle}' for alias '${name}' is not installed"
  while IFS= read -r arg; do run_args+=("$arg"); done < <(jq -r '.run_args[]' <<<"$definition")
  while IFS=$'\t' read -r option_key option_value; do
    run_args+=("--${option_key}" "$option_value")
  done < <(jq -r '(.options // {}) | to_entries[] | [.key, (.value|tostring)] | @tsv' <<<"$definition")
  [[ $# -eq 0 ]] || run_args+=("$@")
  cmd_run "$bundle" ${run_args[@]+"${run_args[@]}"}
}

cmd_alias_run() {
  local name="$1" definition backend kind instance=""
  # The alias's stored port yields to a free one when another instance uses it;
  # an explicit --port for this run still wins.
  local RUN_ALIAS_PORT_SOFT=1
  shift
  local -a overrides=() settings=()
  # Operational flags drive this launch; every other argument changes the
  # alias's launch arguments for this launch only.
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)
        [[ $# -ge 2 ]] || die "Missing value for --port"
        RUN_ALIAS_PORT_SOFT=0
        overrides+=("$1" "$2"); shift 2 ;;
      --name)
        [[ $# -ge 2 ]] || die "Missing value for --name"
        instance="$2"; shift 2 ;;
      *)
        if alias_run_only_flag "$1"; then overrides+=("$1"); else settings+=("$1"); fi
        shift ;;
    esac
  done
  # The instance (and its LiteLLM route) is named after the alias, so clients
  # keep a stable route even when the alias is edited.
  overrides+=(--name "${instance:-$name}")
  definition=$(alias_definition "$name") || die "Alias '${name}' does not exist"
  alias_validate_definition "$definition" || die "Alias '${name}' has an invalid or unsafe definition" \
    "Recreate it with: spark alias edit ${name}"
  if [[ ${#settings[@]} -gt 0 ]]; then
    definition=$(alias_apply_settings "$definition" "${settings[@]}") || exit 1
    alias_validate_definition "$definition" || die "One-off settings make alias '${name}' invalid"
    info "One-off arguments for this run: ${settings[*]} (alias '${name}' unchanged)"
  fi
  backend=$(jq -r '.backend' <<<"$definition")
  kind=$(jq -r '.kind' <<<"$definition")
  case "$kind" in
    guided)
      [[ "$backend" == "$BACKEND" ]] || die "Alias '${name}' targets ${backend}; this machine uses ${BACKEND}" \
        "Create or edit an alias for this backend: spark alias edit ${name}"
      local model SPARK_ALIAS_BYPASS=1
      local -a run_args=()
      model=$(jq -r '.model' <<<"$definition")
      while IFS= read -r arg; do run_args+=("$arg"); done < <(jq -r '.run_args[]' <<<"$definition")
      [[ ${#overrides[@]} -eq 0 ]] || run_args+=("${overrides[@]}")
      cmd_run "$model" ${run_args[@]+"${run_args[@]}"}
      ;;
    captured-vllm)
      [[ "$BACKEND" == "vllm" ]] || die "Alias '${name}' captures a vLLM launch; this machine uses ${BACKEND}" \
        "Create or edit an alias for this backend: spark alias edit ${name}"
      # The captured path shares the same centralized run_backend_vllm launcher.
      run_captured_vllm_definition "$definition" "Alias '${name}'" ${overrides[@]+"${overrides[@]}"}
      ;;
    bundle)
      [[ "$BACKEND" == "vllm" ]] || die "Alias '${name}' captures a vLLM bundle; this machine uses ${BACKEND}"
      run_bundle_alias_definition "$definition" ${overrides[@]+"${overrides[@]}"}
      ;;
    *) die "Alias '${name}' has an unsupported kind: ${kind}" ;;
  esac
}

alias_print_table() {
  local rows
  rows=$(jq -r '
    to_entries
    | sort_by(.key)[]
    | [.key, .value.backend, .value.model, .value.kind]
    | @tsv
  ' "$ALIASES_FILE") || die "Cannot read aliases"

  if [[ -z "$rows" ]]; then
    printf '  No aliases saved.\n'
    return 0
  fi

  awk -F '\t' '
    function rule(width, value, i) {
      value = ""
      for (i = 0; i < width; i++) value = value "-"
      return value
    }
    BEGIN {
      header[1] = "NAME"
      header[2] = "BACKEND"
      header[3] = "MODEL"
      header[4] = "SOURCE"
      for (column = 1; column <= 4; column++) width[column] = length(header[column])
    }
    {
      count++
      name[count] = $1
      backend[count] = $2
      model[count] = $3
      source[count] = $4
      if (length($1) > width[1]) width[1] = length($1)
      if (length($2) > width[2]) width[2] = length($2)
      if (length($3) > width[3]) width[3] = length($3)
      if (length($4) > width[4]) width[4] = length($4)
    }
    END {
      format = "  %-" width[1] "s  %-" width[2] "s  %-" width[3] "s  %s\n"
      printf format, header[1], header[2], header[3], header[4]
      printf format, rule(width[1]), rule(width[2]), rule(width[3]), rule(width[4])
      for (row = 1; row <= count; row++)
        printf format, name[row], backend[row], model[row], source[row]
    }
  ' <<<"$rows"
}

cmd_alias() {
  local action="${1:-help}" name="" force=0 definition
  shift || true
  case "$action" in
    create)
      name="${1:-}"; [[ -n "$name" ]] || die "Usage: spark alias create <alias>"
      definition=$(alias_guided_definition)
      alias_save_definition "$name" "$definition"
      info "Saved alias '${name}'"
      ;;
    edit)
      name="${1:-}"; [[ -n "$name" ]] || die "Usage: spark alias edit <alias>"
      alias_exists "$name" || die "Alias '${name}' does not exist"
      definition=$(alias_guided_definition)
      alias_save_definition "$name" "$definition" 1
      info "Updated alias '${name}'"
      ;;
    set)
      name="${1:-}"
      [[ -n "$name" && $# -ge 2 ]] || die "Usage: spark alias set <alias> <arguments...>" \
        "Spark settings (--mem, --max-len, --max-num-seqs, --kv-cache-dtype, --port, --enforce-eager) or any vLLM argument"
      shift
      local current updated flag before after
      current=$(alias_definition "$name") || die "Alias '${name}' does not exist"
      updated=$(alias_apply_settings "$current" "$@") || exit 1
      if jq -e --argjson a "$current" --argjson b "$updated" -n '$a == $b' >/dev/null; then
        info "Alias '${name}' already uses these arguments"
        return 0
      fi
      alias_save_definition "$name" "$updated" 1
      info "Updated alias '${name}' (previous copy: spark alias rollback ${name})"
      while IFS= read -r flag; do
        before=$(alias_setting_display "$current" "$flag")
        after=$(alias_setting_display "$updated" "$flag")
        [[ "$before" == "$after" ]] || printf '    %s: %s → %s\n' "$flag" "$before" "$after"
      done < <(alias_settings_flags "$@")
      ;;
    capture)
      name="${1:-}"; [[ -n "$name" ]] || die "Usage: spark alias capture <alias> [--force]"
      [[ "${2:-}" == "--force" || -z "${2:-}" ]] || die "Unknown capture flag: ${2:-}"
      [[ "${2:-}" == "--force" ]] && force=1
      cmd_alias_capture "$name" "$force"
      ;;
    list)
      alias_init_store
      alias_print_table
      ;;
    show)
      name="${1:-}"; [[ -n "$name" ]] || die "Usage: spark alias show <alias>"
      alias_definition "$name" | jq .
      ;;
    remove)
      [[ $# -gt 0 ]] || die "Usage: spark alias remove <alias> [<alias>...]"
      local candidate existing duplicate=0 label="" updated i
      local -a names=() definitions=()
      for candidate in "$@"; do
        duplicate=0
        if (( ${#names[@]} > 0 )); then
          for existing in "${names[@]}"; do
            [[ "$candidate" == "$existing" ]] && { duplicate=1; break; }
          done
        fi
        [[ "$duplicate" == "1" ]] && continue
        definition=$(alias_definition "$candidate") || die "Alias '${candidate}' does not exist"
        names+=("$candidate")
        definitions+=("$definition")
      done

      label="${names[0]}"
      for ((i = 1; i < ${#names[@]}; i++)); do label+=", ${names[$i]}"; done
      if (( ${#names[@]} == 1 )); then
        confirm "Remove alias '${names[0]}'?" || { printf '    Aborted.\n'; return 0; }
      else
        confirm "Remove ${#names[@]} aliases (${label})?" || { printf '    Aborted.\n'; return 0; }
      fi

      for i in "${!names[@]}"; do
        alias_save_definition "${names[$i]}" "${definitions[$i]}" 1
      done
      updated=$(jq -c . "$ALIASES_FILE") || die "Cannot read aliases"
      for name in "${names[@]}"; do
        updated=$(jq -c --arg name "$name" 'del(.[$name])' <<<"$updated") || die "Cannot remove alias '${name}'"
      done
      alias_write_file "$ALIASES_FILE" "$updated"
      if (( ${#names[@]} == 1 )); then
        info "Removed alias '${names[0]}'"
      else
        info "Removed ${#names[@]} aliases: ${label}"
      fi
      ;;
    rollback)
      name="${1:-}"; [[ -n "$name" ]] || die "Usage: spark alias rollback <alias>"
      [[ -f "$ALIASES_BACKUP_FILE" ]] || die "No rollback copy for '${name}'"
      definition=$(jq -ce --arg name "$name" '.[$name] // empty' "$ALIASES_BACKUP_FILE" 2>/dev/null || true) \
        || die "No rollback copy for '${name}'"
      confirm "Restore previous '${name}'?" || { printf '    Aborted.\n'; return 0; }
      alias_save_definition "$name" "$definition" 1
      info "Rolled back alias '${name}'"
      ;;
    help|-h|--help)
      cat <<EOF

  ${BOLD}Usage:${NC} spark alias <command>

    create <alias>            Guided alias creation from a model or bundle
    capture <alias> [--force] Capture a live vLLM run exactly
    edit <alias>              Recreate an alias with the guide
    set <alias> <arguments...>
                              Replace or add launch arguments and keep the
                              rest: Spark settings or any vLLM argument
    list                      List local aliases
    show <alias>              Print an alias definition
    remove <alias>...         Remove one or more aliases
    rollback <alias>          Restore its previous definition

  Run an alias with: spark run <alias>
  Change arguments for one run only: spark run <alias> --kv-cache-memory-bytes 12G

EOF
      ;;
    *) die "Unknown alias command: ${action}" "Run 'spark alias --help' for usage" ;;
  esac
}

# Decide whether to launch with --enforce-eager (no CUDA-graph capture → no startup peak).
# Manual flag wins; otherwise: a cached profile that needed eager → eager; a large MoE with no
# measurement (vLLM under-profiles these → big peak) → eager; else off (CUDA graphs, faster).
# Decide --enforce-eager. Sets globals ENFORCE_EAGER (0/1) and EAGER_CALIBRATING (1 when it's
# speculatively trying CUDA graphs to measure the real peak). Sets globals rather than printing so the
# calibration flag propagates to the caller (a command substitution would run in a subshell).
resolve_enforce_eager() {
  EAGER_CALIBRATING=0
  case "${enforce_eager_flag:-auto}" in
    1|yes|on|true)  ENFORCE_EAGER=1; return 0 ;;
    0|no|off|false) ENFORCE_EAGER=0; return 0 ;;
  esac
  # CUDA graphs measured to FIT (a numeric peak on record) → use them (fastest).
  [[ "${WARMUP_PEAK_CUDAGRAPH_GB:-}" =~ ^[0-9]+([.][0-9]+)?$ ]] && { ENFORCE_EAGER=0; return 0; }
  # CUDA graphs tried and didn't fit → stay eager.
  [[ "${WARMUP_PEAK_CUDAGRAPH_GB:-}" == "oom" ]] && { ENFORCE_EAGER=1; return 0; }
  # Only an EAGER peak on record (graphs never tried): calibrate once — try CUDA graphs to learn their
  # peak (cgroup cap + reactive fallback make it safe). If calibration is disabled, stick with eager.
  if [[ -n "${WARMUP_PEAK_EAGER_GB:-}" ]]; then
    if [[ "${CALIBRATE_CUDAGRAPH:-1}" == "1" ]]; then EAGER_CALIBRATING=1; ENFORCE_EAGER=0
    else ENFORCE_EAGER=1; fi
    return 0
  fi
  # No measurement at all + MoE (vLLM under-profiles its warmup) → conservative eager on first launch.
  [[ "${IS_MOE:-0}" == "1" ]] && { ENFORCE_EAGER=1; return 0; }
  ENFORCE_EAGER=0
}

vllm_arg_has_flag() {
  local flag="$1" arg
  for arg in "${vllm_args[@]}"; do
    [[ "$arg" == "$flag" ]] && return 0
  done
  return 1
}

add_vllm_flag_once() {
  local flag="$1"
  vllm_arg_has_flag "$flag" || vllm_args+=("$@")
}

set_vllm_flag_value() {
  local flag="$1" value="$2" arg i skip=0 next=()
  for ((i = 0; i < ${#vllm_args[@]}; i++)); do
    if [[ "$skip" == "1" ]]; then
      skip=0
      continue
    fi
    arg="${vllm_args[$i]}"
    if [[ "$arg" == "$flag" ]]; then
      skip=1
      continue
    fi
    [[ "$arg" != "$flag="* ]] || continue
    next+=("$arg")
  done
  vllm_args=("${next[@]}" "$flag" "$value")
}

hf_command_value() {
  local flag="$1" re
  re="(^|[[:space:]])${flag}[[:space:]]+([^[:space:]]+)"
  if [[ "${HF_RECOMMENDED_COMMAND:-}" =~ $re ]]; then
    local value="${BASH_REMATCH[2]}"
    value="${value#\'}"
    value="${value%\'}"
    printf '%s\n' "$value"
  fi
}

add_recommended_command_flags() {
  local value
  value="$(hf_command_value --load-format)"
  [[ "$value" =~ ^[A-Za-z0-9_.-]+$ ]] && add_vllm_flag_once --load-format "$value"

  value="$(hf_command_value --quantization)"
  [[ "$value" =~ ^[A-Za-z0-9_.+-]+$ ]] && add_vllm_flag_once --quantization "$value"

  value="$(hf_command_value --max-num-batched-tokens)"
  [[ "$value" =~ ^[0-9]+$ ]] && add_vllm_flag_once --max-num-batched-tokens "$value"

  value="$(hf_command_value --stream-interval)"
  [[ "$value" =~ ^[0-9]+$ ]] && add_vllm_flag_once --stream-interval "$value"

  [[ "${HF_RECOMMENDED_COMMAND:-}" == *"--async-scheduling"* ]] && add_vllm_flag_once --async-scheduling
  return 0
}

preferred_mtp_moe_backend() {
  if [[ -n "${SPARK_MTP_MOE_BACKEND:-}" ]]; then
    printf '%s\n' "$SPARK_MTP_MOE_BACKEND"
    return 0
  fi
  if [[ "$ACCEL" == cuda-* && "${IS_MOE:-0}" == "1" && "${GPU_COMPUTE_CAPABILITY:-}" =~ ^12([.][0-9]+)?$ ]]; then
    printf 'flashinfer_cutlass\n'
    return 0
  fi
  printf 'triton\n'
}

resolve_mtp_speculative_config() {
  local spec backend escaped
  spec="${SPARK_MTP_SPECULATIVE_CONFIG:-$(hf_command_value --speculative-config)}"
  [[ -n "$spec" ]] || spec='{"method":"mtp","num_speculative_tokens":3,"moe_backend":"triton"}'
  backend="$(preferred_mtp_moe_backend)"
  [[ -n "$backend" ]] || { printf '%s\n' "$spec"; return 0; }
  escaped=$(printf '%s' "$backend" | sed 's/[\/&]/\\&/g')
  if [[ "$spec" == *'"moe_backend":"'* ]]; then
    spec="$(printf '%s' "$spec" | sed -E "s/\"moe_backend\":\"[^\"]+\"/\"moe_backend\":\"${escaped}\"/")"
  else
    spec="$(printf '%s' "$spec" | sed -E "s/}[[:space:]]*$/,\"moe_backend\":\"${escaped}\"}/")"
  fi
  printf '%s\n' "$spec"
}

resolve_stream_interval() {
  local value
  if [[ "${SPARK_STREAM_INTERVAL:-}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$SPARK_STREAM_INTERVAL"
    return 0
  fi
  if [[ "${CALIBRATED_STREAM_INTERVAL:-}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$CALIBRATED_STREAM_INTERVAL"
    return 0
  fi
  value="$(hf_command_value --stream-interval)"
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$value"
    return 0
  fi
  if [[ "$ACCEL" == cuda-* && "${IS_MOE:-0}" == "1" && "${MTP_ENABLED:-0}" == "1" && "$seqs" == "1" \
        && "${GPU_COMPUTE_CAPABILITY:-}" =~ ^12([.][0-9]+)?$ ]]; then
    printf '%s\n' "${SPARK_SINGLE_STREAM_INTERVAL:-64}"
    return 0
  fi
  return 1
}

resolve_batched_tokens() {
  local env_name="$1" default="$2" value
  value="${!env_name:-}"
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$value"
  elif [[ "${CALIBRATED_MAX_NUM_BATCHED_TOKENS:-}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$CALIBRATED_MAX_NUM_BATCHED_TOKENS"
  else
    printf '%s\n' "$default"
  fi
}

resolve_default_max_num_seqs() {
  local value quant_lc
  if [[ "${CALIBRATED_MAX_NUM_SEQS:-}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$CALIBRATED_MAX_NUM_SEQS"
    return 0
  fi
  value="$(hf_command_value --max-num-seqs)"
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$value"
    return 0
  fi
  quant_lc=$(printf '%s' "${MODEL_QUANTIZATION:-}" | tr '[:upper:]' '[:lower:]')
  if [[ "$ACCEL" == cuda-* && "${IS_MOE:-0}" == "1" && "$quant_lc" =~ (nvfp4|fp8|fp4|modelopt) \
        && "${GPU_COMPUTE_CAPABILITY:-}" =~ ^12([.][0-9]+)?$ ]]; then
    printf '4\n'
    return 0
  fi
  printf '%s\n' "$MAX_NUM_SEQS_DEFAULT"
}

apply_launch_calibration() {
  [[ "${SPARK_IGNORE_CALIBRATION:-0}" == "1" ]] && return 0
  load_launch_calibration "$model"
  [[ "${CALIBRATION_AVAILABLE:-0}" == "1" ]] || return 0
  [[ -z "${max_num_seqs:-}" && "${CALIBRATED_MAX_NUM_SEQS:-}" =~ ^[0-9]+$ ]] && max_num_seqs="$CALIBRATED_MAX_NUM_SEQS"
  if [[ "${MTP_DECIDED:-0}" != "1" && "${CALIBRATED_MTP_ENABLED:-}" =~ ^(0|1)$ ]]; then
    MTP_ENABLED="$CALIBRATED_MTP_ENABLED"
    MTP_DECIDED=1
  fi
}

auto_enable_mtp_if_supported() {
  [[ "${MTP_DECIDED:-0}" == "1" ]] && return 0
  if [[ "${HAS_MTP:-false}" == "true" ]]; then
    MTP_ENABLED=1
    MTP_DECIDED=1
  fi
}

adjust_memory_for_launch_features() {
  [[ "${MTP_ENABLED:-0}" == "1" ]] || return 0
  [[ "$ACCEL" == cuda-* ]] || return 0
  local floor="${MTP_GPU_MEM_UTIL_FLOOR:-0.65}" extra="${MTP_RUNTIME_HEADROOM_GB:-30}" feature_need
  is_mem_util "$floor" || floor="0.65"
  awk -v x="$extra" 'BEGIN{exit !(x+0>=0)}' || extra="30"
  feature_need=$(awk -v w="$WEIGHTS_GB" -v k="$KV_GB" -v x="$extra" -v h="$MEM_HEADROOM_PCT" \
    'BEGIN{ printf "%.1f", (w+k+x)*(1+h/100) }')
  GPU_MEM_UTIL=$(awk -v n="$feature_need" -v T="$TOTAL_MEM_GB" -v f="$floor" \
    'BEGIN{ if(T<=0)T=128; u=n/T; if(u<f)u=f; if(u>0.95)u=0.95; if(u<0.05)u=0.05; printf "%.2f", u }')
  NEED_GB=$(awk -v n="$feature_need" -v u="$GPU_MEM_UTIL" -v T="$TOTAL_MEM_GB" \
    'BEGIN{ floor=u*T; if(n<floor)n=floor; printf "%.1f", n }')
}

auto_fit_context_to_budget() {
  local cname="$1" config_json="$2" reserved free target=""
  [[ -n "${mem:-}" || -n "${max_len:-}" ]] && return 0
  reserved=$(reserved_budget_gb "$cname")
  free=$(effective_free_gb "$reserved")
  awk -v n="${NEED_GB:-0}" -v f="$free" 'BEGIN{ exit !(n > f) }' || return 0
  fit_options "$free"
  if [[ "${KV_CACHE_DTYPE:-auto}" == "fp8" && "${FIT_CTX_FP8:-0}" -gt 0 ]]; then
    target="$FIT_CTX_FP8"
  elif [[ "${KV_CACHE_DTYPE:-auto}" != "fp8" && "${FIT_CTX_AUTO:-0}" -gt 0 ]]; then
    target="$FIT_CTX_AUTO"
    KV_CACHE_DTYPE="auto"
  fi
  [[ -n "$target" ]] || return 0
  MAX_MODEL_LEN="$target"
  recompute_memory "$config_json"
  info "Using max context that fits now: ${MAX_MODEL_LEN}/${MODEL_MAX_LEN} tokens (KV ${KV_CACHE_DTYPE}) — needs ${NEED_GB} GB"
  return 0
}

ask_runtime_tradeoffs() {
  MTP_ENABLED="${MTP_ENABLED:-0}"
  [[ "$dry_run" == "1" ]] && return 0
  is_interactive || return 0

  local ans
  if [[ -z "${mem:-}" && -z "${kv_dtype:-}" ]]; then
    if [[ "${HF_KV_CACHE_FP8_RECOMMENDED:-false}" == "true" ]]; then
      printf "  Use FP8 KV cache? Model card recommends it; lower memory/faster, but still affects precision. [y/N] "
    else
      printf "  Use FP8 KV cache? Lower memory/faster; may affect quality without model card calibration. [y/N] "
    fi
    read -r ans || ans=""
    if [[ "$ans" =~ ^[Yy] ]]; then
      KV_CACHE_DTYPE="fp8"
      recompute_memory "${model_path}/config.json"
    fi
  fi
}

# Tool calling is on by default when Spark knows the model's tool-call parser:
# --tools requires a parser, --no-tools turns it off, and a parser forwarded to
# vLLM (-- --tool-call-parser X) is left to the user. Captured and bundle
# launches keep the tool flags they recorded; --tools still adds Spark's parser.
resolve_tool_calling() {
  if [[ -n "${ALIAS_VLLM_ARGS_JSON:-}" ]]; then
    [[ "$tools" != "auto" ]] || tools=0
    return 0
  fi
  local user_parser=0
  [[ -z "$(run_passthrough_value --tool-call-parser)" ]] || user_parser=1
  case "$tools" in
    0) ;;
    1)
      [[ -n "${TOOL_CALL_PARSER:-}" || "$user_parser" == "1" ]] || die "No tool-call parser known for ${model}; cannot use --tools" \
        "Launch without --tools, or name one: spark run ${model} -- --enable-auto-tool-choice --tool-call-parser <parser>"
      ;;
    *)
      if [[ "$user_parser" == "1" ]]; then
        tools=0
      elif [[ -n "${TOOL_CALL_PARSER:-}" ]]; then
        tools=1
      else
        tools=0
        warn "Tool calling off: no tool-call parser known for ${model}. Add one with: -- --enable-auto-tool-choice --tool-call-parser <parser>"
      fi
      ;;
  esac
}

print_launch_explain() {
  [[ "${explain:-0}" == "1" ]] || return 0
  printf "\n  ${BOLD}Explain${NC}\n"
  printf "    HF:        %s%s\n" "$model" "${HF_REVISION:+ @ ${HF_REVISION}}"
  printf "    Tags:      %s\n" "${HF_TAGS:-none}"
  printf "    Features:  family=%s arch=%s quant=%s moe=%s mtp=%s tools=%s\n" \
    "${MODEL_FAMILY:-unknown}" "${MODEL_ARCHITECTURE:-unknown}" "${MODEL_QUANTIZATION:-unknown}" \
    "${IS_MOE:-0}" "${HAS_MTP:-false}" "${SUPPORTS_TOOLS:-false}"
  if [[ "$tools" == "1" ]]; then
    printf "    Tools:     on (parser %s); disable with --no-tools\n" "${TOOL_CALL_PARSER:-forwarded}"
  else
    printf "    Tools:     off\n"
  fi
  printf "    Card:      runtime=%s context=%s kv_fp8=%s\n" \
    "${HF_RECOMMENDED_RUNTIME:-unknown}" "${HF_RECOMMENDED_CONTEXT:-none}" "${HF_KV_CACHE_FP8_RECOMMENDED:-false}"
  printf "    Hardware:  accel=%s gpu=%s cc=%s driver=%s image=%s\n" \
    "$ACCEL" "${GPU_NAME:-unknown}" "${GPU_COMPUTE_CAPABILITY:-unknown}" "${GPU_DRIVER_VERSION:-unknown}" "$ngc_image"
  [[ -n "${HF_RECOMMENDED_COMMAND:-}" ]] && printf "    Card cmd:  %s\n" "$HF_RECOMMENDED_COMMAND"
  if [[ "${CALIBRATION_AVAILABLE:-0}" == "1" ]]; then
    printf "    Calib:     %.2f tok/s, seqs=%s mtp=%s stream=%s batched=%s\n" \
      "${CALIBRATED_TOKENS_PER_SECOND:-0}" "${CALIBRATED_MAX_NUM_SEQS:-auto}" \
      "${CALIBRATED_MTP_ENABLED:-auto}" "${CALIBRATED_STREAM_INTERVAL:-auto}" \
      "${CALIBRATED_MAX_NUM_BATCHED_TOKENS:-auto}"
  fi
  printf "    vLLM:      "
  shell_join "${vllm_args[@]}"
  printf "    Questions:\n"
  local any=0
  if [[ -z "${mem:-}" && -z "${kv_dtype:-}" ]]; then
    printf "      - KV cache FP8: ask, default no%s\n" \
      "$([[ "${HF_KV_CACHE_FP8_RECOMMENDED:-false}" == "true" ]] && printf ' (card recommends)')"; any=1
  fi
  if [[ "${HAS_MTP:-false}" == "true" ]]; then
    printf "      - MTP: auto-enable%s\n" \
      "$([[ "${MTP_DECIDED:-0}" == "1" && "${MTP_ENABLED:-0}" == "0" ]] && printf ' disabled by override')"; any=1
  fi
  [[ "$any" == "0" ]] && printf "      - none\n"
  return 0
}

# (Re)build vllm_args + docker_cmd from the current $seqs (concurrency), $headroom_gb (cgroup cap
# above NEED) and $enforce_eager. Called once and again on each adaptive-startup retry. Reads/writes
# run_backend_vllm locals via dynamic scope (same pattern as the backend reading cmd_run's flags).
build_launch() {
  ensure_hf_cache_writable
  vllm_args=(vllm serve "$model"
    --trust-remote-code
    --gpu-memory-utilization "$GPU_MEM_UTIL"
    --max-model-len "$MAX_MODEL_LEN"
    --max-num-seqs "$seqs"
    --port "$port")
  local quant_lc use_marlin_atomic=0 mtp_spec="" stream_interval=""
  quant_lc=$(printf '%s' "${MODEL_QUANTIZATION:-}" | tr '[:upper:]' '[:lower:]')
  if [[ "$ACCEL" == cuda-* ]]; then
    # Gemma 4 partial multimodal full attention is incompatible with FlashInfer;
    # its official vLLM launch leaves backend selection automatic.
    [[ "${TOOL_CALL_PARSER:-}" == "gemma4" ]] || add_vllm_flag_once --attention-backend flashinfer
    add_vllm_flag_once --enable-chunked-prefill
    add_vllm_flag_once --enable-prefix-caching
    if [[ "${MAX_MODEL_LEN:-0}" -ge 65536 ]]; then
      add_vllm_flag_once --max-num-batched-tokens "$(resolve_batched_tokens SPARK_MAX_NUM_BATCHED_TOKENS 32768)"
    elif [[ "${IS_MULTIMODAL:-false}" == "true" && "${MAX_MODEL_LEN:-0}" -gt 2048 ]]; then
      # Some multimodal encoders need more than vLLM's 2048-token batch default,
      # even when image input is disabled. The fitted context is a safe upper bound.
      add_vllm_flag_once --max-num-batched-tokens "$MAX_MODEL_LEN"
    fi
  fi
  if [[ "$ACCEL" == cuda-* && "${IS_MOE:-0}" == "1" && "$quant_lc" =~ (nvfp4|fp8|fp4|modelopt) ]]; then
    add_vllm_flag_once --moe-backend marlin
    use_marlin_atomic=1
  fi
  add_recommended_command_flags
  [[ "$KV_CACHE_DTYPE" == "auto" ]] || vllm_args+=(--kv-cache-dtype "$KV_CACHE_DTYPE")
  [[ "$enforce_eager" == "1" ]] && vllm_args+=(--enforce-eager)
  [[ -n "$REASONING_PARSER" && "$no_reasoning" != "1" ]] && vllm_args+=(--reasoning-parser "$REASONING_PARSER")
  [[ "$tools" == "1" && -n "$TOOL_CALL_PARSER" ]] && vllm_args+=(--enable-auto-tool-choice --tool-call-parser "$TOOL_CALL_PARSER")
  if [[ "${MTP_ENABLED:-0}" == "1" ]]; then
    if [[ "${vllm_speculation_passthrough:-0}" != "1" ]]; then
      mtp_spec="$(resolve_mtp_speculative_config)"
      vllm_args+=(--speculative-config "$mtp_spec")
    fi
    set_vllm_flag_value --max-num-batched-tokens "$(resolve_batched_tokens SPARK_MTP_MAX_NUM_BATCHED_TOKENS 32768)"
    if stream_interval="$(resolve_stream_interval 2>/dev/null)"; then
      add_vllm_flag_once --stream-interval "$stream_interval"
    fi
  fi
  # Captured aliases preserve the effective vLLM command, including flags that
  # Spark normally derives from the hardware/model profile. Docker safety and
  # capacity checks are still rebuilt for the current host below.
  if [[ -n "${ALIAS_VLLM_ARGS_JSON:-}" ]]; then
    vllm_args=()
    while IFS= read -r arg; do vllm_args+=("$arg"); done < <(jq -r '.[]' <<<"$ALIAS_VLLM_ARGS_JSON")
    use_marlin_atomic=0
    # Runtime fitting/retries can adjust these fields after the recipe was
    # resolved. The executed argv must match its admission budget and plan.
    set_vllm_flag_value --gpu-memory-utilization "$GPU_MEM_UTIL"
    set_vllm_flag_value --max-model-len "$MAX_MODEL_LEN"
    set_vllm_flag_value --max-num-seqs "$seqs"
    set_vllm_flag_value --port "$port"
    set_vllm_flag_value --kv-cache-dtype "$KV_CACHE_DTYPE"
    local -a graph_args=()
    for arg in "${vllm_args[@]}"; do
      [[ "$arg" == "--enforce-eager" ]] || graph_args+=("$arg")
    done
    vllm_args=("${graph_args[@]}")
    [[ "$enforce_eager" != "1" ]] || vllm_args+=(--enforce-eager)
  fi
  if [[ -n "${BUNDLE_MODEL_LOAD_PATH:-}" ]]; then
    vllm_args[2]="$BUNDLE_MODEL_LOAD_PATH"
    local resolved_args
    resolved_args=$(jq -nc --args '$ARGS.positional' -- "${vllm_args[@]}")
    resolved_args=$(bundle_vllm_remove_flag_json "$resolved_args" --revision)
    vllm_args=()
    while IFS= read -r arg; do vllm_args+=("$arg"); done < <(jq -r '.[]' <<<"$resolved_args")
  fi
  [[ "$tools" == "1" && -n "$TOOL_CALL_PARSER" ]] \
    && add_vllm_flag_once --enable-auto-tool-choice --tool-call-parser "$TOOL_CALL_PARSER"
  [[ "$text_only" == "1" && "$IS_MULTIMODAL" == "true" ]] \
    && add_vllm_flag_once --limit-mm-per-prompt '{"image":0}'
  [[ ${#vllm_passthrough_args[@]} -eq 0 ]] || vllm_args+=("${vllm_passthrough_args[@]}")

  if gateway_protected; then set_vllm_flag_value --host 127.0.0.1; fi

  # Per-container hard ceiling = NEED + warmup headroom (the startup peak's room). --memory-swap is
  # set higher (by the provisioned swap) so the LOAD-time peak — the loader transiently needs ~2x the
  # weights — can spill into host swap and complete, instead of the container cgroup-OOMing mid-load.
  # The steady state still lives inside --memory (RAM); admission guarantees it fits.
  mem_limit_mib=""
  mem_swap_mib=""
  if [[ "$ACCEL" != "cuda-discrete" && "$no_mem_limit" != "1" ]]; then
    mem_limit_mib=$(awk -v n="$NEED_GB" -v h="$headroom_gb" \
      'BEGIN{ v=(n+h)*1024; iv=int(v); if(v>iv) iv++; printf "%d", iv }')
    mem_swap_mib=$(awk -v m="$mem_limit_mib" -v s="$SWAP_PROVISION_GB" \
      'BEGIN{ printf "%d", m + (s>0 ? s : 0)*1024 }')
  fi
  docker_cmd=(docker run -d
    --restart unless-stopped
    --gpus all
    --network host
    --ipc=host
    --user "$(id -u):$(id -g)"
    --workdir /tmp
    -e HOME=/tmp -e USER=spark -e LOGNAME=spark
    -e HF_HOME=/tmp/huggingface
    -e HF_HUB_CACHE=/tmp/huggingface/hub
    --ulimit memlock=-1
    --ulimit stack=67108864
    -v "${HF_CACHE_DIR}:/tmp/huggingface"
    --name "$cname"
    --label spark.managed=1
    --label "spark.model=${model}"
    --label "spark.instance=${instance:-$(default_instance_name "$model")}"
    --label "spark.api=${BUNDLE_API_KIND:-chat}"
    --label "spark.port=${port}"
    --label "spark.need_gb=${NEED_GB}"
    --label "spark.weights_gb=${WEIGHTS_GB}"
    --label "spark.kv_gb=${KV_GB}"
    --label "spark.max_model_len=${MAX_MODEL_LEN}"
    --label "spark.is_multimodal=${IS_MULTIMODAL}")
  if [[ "$ngc_image" == vllm/vllm-openai:* ]]; then
    # The official image already has `vllm serve` as its entrypoint. USER and
    # LOGNAME also let its Python runtime resolve Spark's unprivileged host UID.
    docker_cmd+=(-e USER=spark -e LOGNAME=spark)
  fi
  [[ "$use_marlin_atomic" == "1" ]] && docker_cmd+=(-e VLLM_MARLIN_USE_ATOMIC_ADD=1)
  if [[ -n "${ALIAS_VLLM_ENV_JSON:-}" ]]; then
    local env_pair
    while IFS= read -r env_pair; do docker_cmd+=(-e "$env_pair"); done \
      < <(jq -r 'to_entries[] | "\(.key)=\(.value)"' <<<"$ALIAS_VLLM_ENV_JSON")
  fi
  if [[ "${BUNDLE_ACTIVE:-0}" == "1" ]]; then
    docker_cmd+=(
      --label "spark.bundle.name=${BUNDLE_ACTIVE_NAME}"
      --label "spark.bundle.hash=${BUNDLE_ACTIVE_HASH}"
      --label "spark.model.load_path=${BUNDLE_MODEL_LOAD_PATH:-$model}"
      --label "spark.bundle.artifact=${BUNDLE_ARTIFACT_KEY}"
      --label "spark.kv.estimated=$([[ "$KV_UNCERTAIN" == "1" ]] && printf false || printf true)"
      --label "spark.bundle.options=${BUNDLE_ACTIVE_OPTIONS_JSON}"
      --label "spark.bundle.run_args=${BUNDLE_ACTIVE_RUN_ARGS_JSON}")
  fi
  [[ -n "$mem_limit_mib" ]] && docker_cmd+=(--memory "${mem_limit_mib}m" --memory-swap "${mem_swap_mib}m" --label "spark.mem_limit_mib=${mem_limit_mib}")
  if [[ "${BUNDLE_LAUNCHER_JSON:-[]}" != '[]' ]]; then
    local launcher=()
    while IFS= read -r arg; do launcher+=("$arg"); done < <(jq -r '.[]' <<<"$BUNDLE_LAUNCHER_JSON")
    docker_cmd+=(--entrypoint "${launcher[0]}" "${ALIAS_VLLM_IMAGE_ID:-$ngc_image}")
    container_vllm_args=()
    [[ ${#launcher[@]} -le 1 ]] || container_vllm_args+=("${launcher[@]:1}")
    container_vllm_args+=("${vllm_args[@]:2}")
    return 0
  fi
  docker_cmd+=("${ALIAS_VLLM_IMAGE_ID:-$ngc_image}")
  container_vllm_args=("${vllm_args[@]}")
  if [[ "${ALIAS_VLLM_ENTRYPOINT:-}" == "true" || \
        ( -z "${ALIAS_VLLM_ENTRYPOINT:-}" && "$ngc_image" == vllm/vllm-openai:* ) ]]; then
    container_vllm_args=("${vllm_args[@]:2}")
  fi
  return 0
}

# Lines of a container log that name a failure (Python exception lines, CUDA/kernel kills), oldest
# first, without exact repeats. Empty when the log has none.
startup_error_lines() {
  grep -E '[A-Za-z_][A-Za-z0-9_.]*(Error|Exception): |CUDA out of memory|Out of memory|Killed' <<<"$1" \
    | awk '!seen[$0]++' | tail -n "${2:-4}" | cut -c1-400 || true
}

# Explain a launch whose container died or crash-looped, and leave it stopped: root-cause lines from
# its log (else the last lines), what Spark did with the container, and where the full log is.
# docker stop is a no-op on a container that already exited, so its status tells the truth. The
# hints name the container: a stopped instance no longer resolves by its instance name.
report_failed_startup() {
  local cname="$1" logs cause restarts
  logs=$(docker logs --tail 200 "$cname" 2>&1 || true)
  restarts=$(docker inspect -f '{{.RestartCount}}' "$cname" 2>/dev/null || true)
  if [[ "$restarts" =~ ^[0-9]+$ && "$restarts" -gt 0 ]]; then
    printf "    The container kept crashing at startup: Docker restarted it %s time%s.\n" \
      "$restarts" "$([[ "$restarts" -eq 1 ]] || printf s)" >&2
  fi
  cause=$(startup_error_lines "$logs")
  if [[ -n "$cause" ]]; then
    printf "    ${DIM}Root cause (container log):${NC}\n" >&2
    printf '%s\n' "$cause" | sed 's/^/      /' >&2
  elif [[ -n "$logs" ]]; then
    printf "    ${DIM}Last logs:${NC}\n" >&2
    tail -15 <<<"$logs" | sed 's/^/      /' >&2
  fi
  if docker stop "$cname" >/dev/null 2>&1; then
    printf "    Stopped %s so it does not keep restarting; it is kept for inspection.\n" "$cname" >&2
  else
    printf "    Could not stop %s — stop it with: ${BOLD}spark stop %s${NC}\n" "$cname" "$cname" >&2
  fi
  printf "    Full log: ${BOLD}spark logs %s${NC}\n\n" "$cname" >&2
}

# Watch a just-launched vLLM container until it serves or stops. Echoes one of:
#   ready | timeout | exit:oom | exit:kv-memory | exit:mamba:<N> | exit:other
# Progress lines go to stderr so the caller can capture the verdict from stdout.
# The launch uses --restart unless-stopped, so a container that dies at startup is "restarting" only
# for the ~100 ms Docker waits before starting it again, and reads as "running" for the rest of every
# crash cycle. A restart count above zero on this freshly created container is therefore the
# reliable sign of a crash loop; without it the wait burns the whole timeout on a dead launch.
await_startup() {
  local cname="$1" port="$2" timeout="$3"
  local interval="${STARTUP_POLL_INTERVAL:-3}" ticks=0 st restarts oom logs n last since deadline events
  since=$(date +%s)
  deadline=$((SECONDS + timeout))
  while [[ "$SECONDS" -lt "$deadline" ]]; do
    st="" restarts=""
    read -r st restarts _ < <(docker inspect -f '{{.State.Status}} {{.RestartCount}}' "$cname" 2>/dev/null || true) || true
    [[ "$restarts" =~ ^[0-9]+$ ]] || restarts=0
    if [[ -n "$st" && ( ( "$st" != "running" && "$st" != "created" ) || "$restarts" -gt 0 ) ]]; then
      oom=$(docker inspect -f '{{.State.OOMKilled}}' "$cname" 2>/dev/null || echo "false")
      if [[ "$oom" != "true" && "$restarts" -gt 0 ]]; then
        # Docker clears OOMKilled when it restarts the container; the event stream keeps the kill.
        events=$(docker events --since "$since" --until "$(( $(date +%s) + 1 ))" \
          --filter "container=${cname}" --filter event=oom --format '{{.Action}}' 2>/dev/null || true)
        [[ "$events" != *oom* ]] || oom=true
      fi
      logs=$(docker logs --tail 200 "$cname" 2>&1 || true)
      # Let Spark handle startup failures without Docker racing its adaptive retry.
      [[ "$st" == "exited" || "$st" == "dead" ]] || docker stop "$cname" >/dev/null 2>&1 || true
      [[ "$oom" == "true" ]] && { printf 'exit:oom\n'; return 0; }
      if grep -qiE 'No available memory for (the )?cache blocks|Available KV cache memory:[[:space:]]*-' <<< "$logs"; then
        printf 'exit:kv-memory\n'; return 0
      fi
      n=$(grep -oiE 'max_num_seqs to at most [0-9]+' <<< "$logs" | grep -oE '[0-9]+' | head -1)
      if [[ -z "$n" ]] && grep -qiE 'mamba cache blocks|exceeds available .*cache blocks' <<< "$logs"; then
        n=64   # pattern matched but no number parsed — conservative fallback
      fi
      [[ -n "$n" ]] && { printf 'exit:mamba:%s\n' "$n"; return 0; }
      printf 'exit:other\n'; return 0
    fi
    if model_api_ready "$port" "${BUNDLE_API_KIND:-chat}"; then
      printf 'ready\n'; return 0
    fi
    ticks=$((ticks + 1))
    if [[ $((ticks % 5)) -eq 0 ]]; then
      last=$(docker logs --tail 1 "$cname" 2>&1 | tail -1 | cut -c1-80)
      [[ -n "$last" ]] && printf "    ${DIM}%s${NC}\n" "$last" >&2
    fi
    sleep "$interval"
  done
  printf 'timeout\n'
}

# vLLM in a Docker container with NVIDIA GPUs. Reads cmd_run's flag locals.
run_backend_vllm() {
  is_safe_model_ref "$model" || die "Invalid model reference: $model" "Use a HuggingFace model like org/name"
  [[ -z "$port" ]] || is_port "$port" || die "Invalid --port value: $port" "Expected an integer from 1 to 65535"
  [[ -z "$mem" ]] || is_mem_util "$mem" || die "Invalid --mem value: $mem" "Expected a number from 0.0 to 1.0"
  [[ -z "$max_len" ]] || is_positive_int "$max_len" || die "Invalid --max-len value: $max_len" "Expected a positive integer"
  [[ -z "$kv_dtype" || "$kv_dtype" =~ ^(auto|bfloat16|fp8)$ ]] || die "Invalid --kv-cache-dtype value: $kv_dtype" "Expected: auto, bfloat16, or fp8"
  [[ -z "$max_num_seqs" ]] || is_positive_int "$max_num_seqs" || die "Invalid --max-num-seqs value: $max_num_seqs" "Expected a positive integer"

  local mtp_env_was_set=0 MTP_DECIDED=0
  [[ -n "${MTP_ENABLED+x}" ]] && mtp_env_was_set=1
  MTP_ENABLED="${MTP_ENABLED:-0}"
  [[ "$mtp_env_was_set" == "1" ]] && MTP_DECIDED=1
  case "${mtp_flag:-auto}" in
    1) MTP_ENABLED=1; MTP_DECIDED=1 ;;
    0) MTP_ENABLED=0; MTP_DECIDED=1 ;;
  esac

  # Launched without its bundle, the OCR model is still not a chat model.
  [[ "$model" != "$OCR_MODEL" ]] || BUNDLE_API_KIND=ocr

  local cname CAPACITY_RECLAIM_GB=0 instance route
  instance="${RUN_INSTANCE_NAME:-}"
  [[ -n "$instance" ]] || instance=$(default_instance_name "$model")
  is_safe_instance_name "$instance" || die "Invalid instance name: ${instance}"
  # Clients reach the OCR as vllm/ocr: a chat model there would answer them.
  [[ "$instance" != "$OCR_INSTANCE" || "${BUNDLE_API_KIND:-chat}" == ocr ]] \
    || die "Instance name '${OCR_INSTANCE}' is reserved for the OCR model" "Choose another --name."
  cname=$(container_name_for_instance "$model" "$instance")
  route=$(instance_route_name "$model" "$instance")

  # Is this instance already running? One model may run as several instances;
  # only the same instance name (or its container name) collides.
  local existing existing_row existing_model="" existing_instance="" existing_port=""
  existing_row=$(list_managed_containers | awk -F'\t' -v i="$instance" -v c="$cname" \
    '$7 == i || $1 == c {print; exit}')
  existing=$(cut -f1 <<<"$existing_row")
  existing_model=$(cut -f2 <<<"$existing_row")
  existing_instance=$(cut -f7 <<<"$existing_row")
  existing_port=$(cut -f3 <<<"$existing_row")
  [[ -z "$existing" ]] && docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^${cname}$" && existing="$cname"
  if [[ -n "$existing" && "$dry_run" != "1" ]]; then
    if [[ "$force" == "1" ]]; then
      CAPACITY_RECLAIM_GB=$(list_managed_containers | awk -F'\t' -v c="$existing" '$1 == c {print $4; exit}')
      CAPACITY_RECLAIM_GB="${CAPACITY_RECLAIM_GB:-0}"
    else
      if [[ -n "$existing_instance" && "$existing_instance" != "$instance" ]]; then
        err "Instance '${instance}' needs container '${cname}', already used by instance '${existing_instance}'"
      else
        err "Instance '${instance}' is already running (model '${existing_model:-$model}', container '${existing}')"
      fi
      printf "    Run another instance:  add --name <new-name> (e.g. spark run %s --name %s-2)\n" \
        "${RUN_REQUESTED_REF:-$model}" "$instance"
      printf "    Replace this instance: rerun the same command with --force\n"
      printf "    Stop it first:         spark stop %s\n" "${existing_instance:-$existing}"
      exit 1
    fi
  fi

  # Establish private gateway credentials before changing a real backend.
  if [[ "$dry_run" != 1 ]]; then
    [[ "${BUNDLE_API_KIND:-chat}" != systemone ]] || systemone_gateway_preflight || return 1
    gateway_prepare_runtime vllm || return 1
  fi
  # Dry-runs never remove containers; cleanup happens only for a real launch.


  # Resolve model path. If it is not downloaded, fetch just the metadata so we can
  # size it and decide whether to pull the full weights (capacity-first).
  local model_path needs_download=0
  if [[ -n "${BUNDLE_MODEL_PATH:-}" ]]; then
    model_path="$BUNDLE_MODEL_PATH"
  elif ! model_path=$(resolve_model_path "$model" "${BUNDLE_TARGET_REVISION:-}"); then
    # Only offer to download interactively (a TTY, or SPARK_ASSUME_INTERACTIVE).
    if [[ "$dry_run" == "1" || "$no_pull" == "1" || ( ! -t 0 && -z "${SPARK_ASSUME_INTERACTIVE:-}" ) ]]; then
      err "Model '${model}' not found in HF cache"
      printf "    Download it first: spark pull %s\n" "$model"
      exit 1
    fi
    warn "Model '${model}' is not downloaded — fetching metadata to check if it fits..."
    fetch_model_metadata "$model" || die "Could not fetch model metadata" "Check the model name and your connection"
    model_path=$(resolve_model_path "$model" "${BUNDLE_TARGET_REVISION:-}") || die "Metadata download did not produce a usable snapshot"
    needs_download=1
    REGEN_PROFILE=1   # no cached profile yet; size from the fetched metadata
  fi

  # Profile (sizes memory by the model's NEED: weights + KV + cushion)
  REGEN_PROFILE="${REGEN_PROFILE:-$regen}"
  KV_CACHE_DTYPE="${kv_dtype:-}"
  profile_model "$model" "$model_path"
  auto_enable_mtp_if_supported

  # Apply effective settings (these override whatever a cached profile baked in),
  # then always recompute memory so the reservation reflects this run's flags.
  [[ -n "$max_len" ]] && MAX_MODEL_LEN="$max_len"
  [[ -n "$kv_dtype" ]] && KV_CACHE_DTYPE="$kv_dtype"
  [[ -z "$KV_CACHE_DTYPE" ]] && KV_CACHE_DTYPE="auto"
  recompute_memory "${model_path}/config.json"
  auto_fit_context_to_budget "$cname" "${model_path}/config.json"
  apply_launch_calibration
  adjust_memory_for_launch_features
  if [[ -n "$mem" ]]; then
    # Manual fraction: derive need from it so budget accounting stays coherent.
    GPU_MEM_UTIL="$mem"
    NEED_GB=$(awk -v m="$mem" -v T="$TOTAL_MEM_GB" 'BEGIN{ printf "%.1f", m*T }')
  fi
  [[ "$no_reasoning" == "1" ]] && REASONING_PARSER=""

  validate_profile_values
  resolve_tool_calling

  # Capacity check BEFORE touching anything (and before pulling weights).
  if [[ "$needs_download" == "1" ]]; then
    local reserved free
    reserved=$(reserved_budget_gb "$cname")
    free=$(effective_free_gb "$reserved")
    if awk -v n="$NEED_GB" -v f="$free" 'BEGIN{ exit !(n > f) }'; then
      # Does not fit at the requested context (sized from metadata, before downloading).
      err "Not enough memory to start this model"
      printf "    Needs:  %s GB    Free:  %s GB\n" "$NEED_GB" "$free"
      fit_options "$free"
      if [[ "$FIT_POSSIBLE" == "1" && -z "$mem" ]] && is_interactive; then
        printf "\n    Choose what to do:\n"
        local i=1 oa="" of="" choice dl ca
        [[ "$FIT_CTX_AUTO" -gt 0 ]] && { printf "      %d) download + start at %s tokens (KV auto)\n" "$i" "$FIT_CTX_AUTO"; oa="$i"; i=$((i+1)); }
        [[ "$FIT_CTX_FP8" -gt 0 ]] && { printf "      %d) download + start at %s tokens (KV fp8)\n" "$i" "$FIT_CTX_FP8"; of="$i"; i=$((i+1)); }
        printf "      %d) download only (don't start)\n" "$i"; dl="$i"; i=$((i+1))
        printf "      %d) cancel\n" "$i"; ca="$i"
        while true; do
          printf "    > "; read -r choice || choice="$ca"
          if [[ -n "$oa" && "$choice" == "$oa" ]]; then max_len="$FIT_CTX_AUTO"; kv_dtype="auto"; break
          elif [[ -n "$of" && "$choice" == "$of" ]]; then max_len="$FIT_CTX_FP8"; kv_dtype="fp8"; break
          elif [[ "$choice" == "$dl" ]]; then download_model_full "$model"; info "Downloaded ${model}. Free memory then: spark run ${model}"; exit 0
          elif [[ "$choice" == "$ca" ]]; then printf "    Aborted.\n"; exit 0
          else printf "    Enter a number from 1 to %s.\n" "$ca"; fi
        done
      else
        [[ -z "$mem" ]] && print_fit_suggestion "$model"
        if [[ -z "$mem" ]] && is_interactive && confirm "Download it anyway (without starting)?"; then
          download_model_full "$model"
          info "Downloaded ${model}. Free memory then: spark run ${model}"
          exit 0
        fi
        printf "    Aborted. Nothing downloaded beyond metadata.\n"
        exit 1
      fi
    else
      # Fits: confirm the (large) download, then continue to launch.
      if ! confirm "Model fits (needs ${NEED_GB} GB, ${free} GB free). Download and start?"; then
        printf "    Aborted.\n"
        exit 0
      fi
    fi

    # Download the full weights and re-profile at the effective context.
    download_model_full "$model"
    model_path=$(resolve_model_path "$model" "${BUNDLE_TARGET_REVISION:-}") || die "Download did not produce a usable snapshot"
    REGEN_PROFILE=1
    profile_model "$model" "$model_path"
    auto_enable_mtp_if_supported
    [[ -n "$max_len" ]] && MAX_MODEL_LEN="$max_len"
    [[ -n "$kv_dtype" ]] && KV_CACHE_DTYPE="$kv_dtype"
    [[ -z "$KV_CACHE_DTYPE" ]] && KV_CACHE_DTYPE="auto"
    recompute_memory "${model_path}/config.json"
    auto_fit_context_to_budget "$cname" "${model_path}/config.json"
    apply_launch_calibration
    adjust_memory_for_launch_features
    if [[ -n "$mem" ]]; then GPU_MEM_UTIL="$mem"; NEED_GB=$(awk -v m="$mem" -v T="$TOTAL_MEM_GB" 'BEGIN{ printf "%.1f", m*T }'); fi
    [[ "$no_reasoning" == "1" ]] && REASONING_PARSER=""
    validate_profile_values
  fi
  verify_capacity "$NEED_GB" "$cname" "$dry_run" "$mem" "$model" "${model_path}/config.json"
  ask_runtime_tradeoffs
  recompute_memory "${model_path}/config.json"
  auto_fit_context_to_budget "$cname" "${model_path}/config.json"
  apply_launch_calibration
  adjust_memory_for_launch_features
  if [[ -n "$mem" ]]; then GPU_MEM_UTIL="$mem"; NEED_GB=$(awk -v m="$mem" -v T="$TOTAL_MEM_GB" 'BEGIN{ printf "%.1f", m*T }'); fi
  [[ "$no_reasoning" == "1" ]] && REASONING_PARSER=""
  verify_capacity "$NEED_GB" "$cname" "$dry_run" "$mem" "$model" "${model_path}/config.json"
  validate_profile_values

  # Assign a port (auto unless --port given). Reject one that another model or
  # anything outside Spark holds: a foreign server would answer the readiness
  # probe. The instance this launch replaces frees its own port.
  local port_holder=""
  if [[ -z "$port" ]]; then
    port=$(next_free_port "$DEFAULT_PORT")
  elif list_managed_containers | awk -F'\t' -v p="$port" -v c="$existing" '$3 == p && $1 != c {found=1} END {exit !found}'; then
    port_holder="another instance"
  elif [[ -z "$existing" || ( -n "$existing_port" && "$existing_port" != "$port" ) ]] && port_in_use "$port"; then
    port_holder="a process or container outside Spark"
  fi
  if [[ -n "$port_holder" ]]; then
    if [[ "${RUN_PORT_SOFT:-0}" == "1" ]]; then
      # A stored (alias) or bundle-default port is a preference, not a demand.
      local wanted_port="$port"
      port=$(next_free_port "$wanted_port")
      warn "Port ${wanted_port} is used by ${port_holder}; using port ${port}. Override with --port."
    elif [[ "$dry_run" == "1" ]]; then
      warn "Port ${port} is currently used; a real launch would require a free port."
    else
      die "Port ${port} is already used by ${port_holder}" "Pick a free port or omit --port to auto-assign"
    fi
  fi

  # Captured aliases pin their image; other launches use the normal resolver.
  local ngc_image recommended_image="${HF_RECOMMENDED_IMAGE:-}"
  if [[ -n "${ALIAS_VLLM_IMAGE:-}" ]]; then
    ngc_image="$ALIAS_VLLM_IMAGE"
  else
    ngc_image=$(detect_ngc_image)
    if [[ ! "$recommended_image" =~ ^vllm/vllm-openai:[A-Za-z0-9_.-]+$ && \
          -f "${model_path}/README.md" ]]; then
      recommended_image=$(grep -Eo 'vllm/vllm-openai:[A-Za-z0-9_.-]+' "${model_path}/README.md" 2>/dev/null | head -1 || true)
    fi
    if [[ -z "${SPARK_VLLM_IMAGE:-}" && \
          "$recommended_image" =~ ^vllm/vllm-openai:[A-Za-z0-9_.-]+$ ]] && \
       docker image inspect "$recommended_image" >/dev/null 2>&1; then
      ngc_image="$recommended_image"
    fi
  fi
  [[ -z "$ngc_image" ]] && die "No vLLM container image found" "Run: spark setup"

  # Concurrency cap (raise with --max-num-seqs); cgroup headroom for the startup peak (cached per
  # model, else default); and enforce-eager (kills the torch.compile/CUDA-graph peak). The adaptive
  # loop below lowers $seqs for cache-block errors and flips $enforce_eager on a warmup OOM.
  apply_launch_calibration
  local seqs="${max_num_seqs:-$(resolve_default_max_num_seqs)}"
  load_warmup_cache "$model"   # sets WARMUP_PEAK_EAGER_GB / WARMUP_PEAK_CUDAGRAPH_GB
  local enforce_eager
  resolve_enforce_eager   # sets ENFORCE_EAGER + EAGER_CALIBRATING (globals, propagate to here)
  enforce_eager="$ENFORCE_EAGER"
  # Cgroup headroom above NEED: from the measured peak of the mode we're about to run (eager peak for
  # an eager run, CUDA-graph peak for a graph run). A non-numeric value — "" (no measurement) or "oom",
  # or a calibration attempt with no graph peak yet — falls back to the generous default, so the cap
  # never OOMs an attempt before we've learned its real peak.
  local headroom_gb cudagraph_oomed=0 mode_peak=""
  if [[ "$enforce_eager" == "1" ]]; then mode_peak="${WARMUP_PEAK_EAGER_GB:-}"; else mode_peak="${WARMUP_PEAK_CUDAGRAPH_GB:-}"; fi
  headroom_gb=$(awk -v p="$mode_peak" -v n="$NEED_GB" -v d="$WARMUP_HEADROOM_GB" \
    'BEGIN{ if(p+0<=0){ printf "%d", d; exit } h=p-n; if(h<4)h=4; printf "%.0f", h }')
  [[ "${EAGER_CALIBRATING:-0}" == "1" ]] && info "Calibrating: trying CUDA graphs once to measure the real peak (auto-falls back to eager if it doesn't fit)."
  local vllm_args=() container_vllm_args=() docker_cmd=() mem_limit_mib=""
  build_launch

  # Memory accounting breakdown (shown in dry-run and at launch).
  local reserved free
  reserved=$(reserved_budget_gb "$cname")
  free=$(effective_free_gb "$reserved")
  print_memory_plan "$model" "$cname" "$port" "$reserved" "$free"

  if [[ "$dry_run" == "1" ]]; then
    print_launch_explain
    printf "${DIM}# Docker command that would be executed:${NC}\n"
    shell_join "${docker_cmd[@]}" "${container_vllm_args[@]}"
    printf "\n"
    return 0
  fi

  if [[ -n "$existing" && "$force" == "1" ]]; then
    docker stop "$existing" >/dev/null 2>&1 || true
    docker rm "$existing" >/dev/null 2>&1 || true
    CAPACITY_RECLAIM_GB=0
    verify_capacity "$NEED_GB" "$cname" 0 "$mem" "$model" "${model_path}/config.json"
  fi
  info "Serving up to ${seqs} concurrent requests. Raise with --max-num-seqs N (uses more memory)."

  # Supervised adaptive launch: start the container, wait until it serves, and auto-retry
  # recoverable startup failures. Levers: lower $seqs (concurrency) for cache-block errors;
  # raise the vLLM memory fraction when multimodal profiling leaves no KV reservation; flip
  # $enforce_eager (removes the torch.compile/CUDA-graph startup peak) on a warmup OOM.
  local attempt=0 serve_state="nowait"
  while : ; do
    docker rm -f "$cname" >/dev/null 2>&1 || true
    printf "\n"
    local run_log run_exit=0
    run_log=$(mktemp)
    "${docker_cmd[@]}" "${container_vllm_args[@]}" >"$run_log" 2>&1 || run_exit=$?
    if [[ "$run_exit" -ne 0 ]]; then
      err "docker run failed (exit $run_exit)"
      if docker logs "$cname" >/dev/null 2>&1; then
        printf "    ${DIM}Last logs:${NC}\n"
        docker logs --tail 10 "$cname" 2>&1 | sed 's/^/    /'
      elif [[ -s "$run_log" ]]; then
        printf "    ${DIM}Output:${NC}\n"
        tail -10 "$run_log" | sed 's/^/    /'
      fi
      rm -f "$run_log"
      exit 1
    fi
    rm -f "$run_log"

    if [[ "$no_wait" == "1" ]]; then
      serve_state="nowait"
      break
    fi

    printf "  Starting %s — waiting for it to serve (up to %ss)...\n" "$cname" "$STARTUP_TIMEOUT"
    local status
    status=$(await_startup "$cname" "$port" "$STARTUP_TIMEOUT")
    case "$status" in
      ready)
        serve_state="ready"; break ;;
      timeout)
        serve_state="timeout"; break ;;
      exit:mamba:*)
        local n="${status##*:}"
        if [[ "$attempt" -lt "$STARTUP_MAX_RETRIES" && "$n" =~ ^[0-9]+$ && "$n" -ge 1 && "$n" -lt "$seqs" ]]; then
          attempt=$((attempt + 1)); seqs="$n"
          info "This size only fits ${n} concurrent requests — retrying with --max-num-seqs ${n}."
          build_launch
          continue
        fi
        err "vLLM couldn't start within the concurrency this size allows."
        report_failed_startup "$cname"
        exit 1 ;;
      exit:kv-memory)
        local next_util next_need retry_reserved retry_free
        next_util=$(awk -v u="$GPU_MEM_UTIL" 'BEGIN { n=u+0.15; if(n>0.95)n=0.95; printf "%.2f", n }')
        next_need=$(awk -v u="$next_util" -v t="$TOTAL_MEM_GB" 'BEGIN { printf "%.1f", u*t }')
        retry_reserved=$(reserved_budget_gb "$cname")
        retry_free=$(effective_free_gb "$retry_reserved")
        if [[ "$attempt" -lt "$STARTUP_MAX_RETRIES" && -z "$mem" && "$next_util" != "$GPU_MEM_UTIL" ]] &&
            awk -v n="$next_need" -v f="$retry_free" 'BEGIN { exit !(n <= f) }'; then
          attempt=$((attempt + 1))
          GPU_MEM_UTIL="$next_util"
          NEED_GB="$next_need"
          info "KV cache reservation too small — retrying with --gpu-memory-utilization ${next_util}."
          build_launch
          continue
        fi
        err "vLLM could not reserve KV cache memory for ${model}."
        if [[ -n "$mem" ]]; then
          printf "    Raise --mem above %s, reduce --max-len, or use --text-only.\n" "$GPU_MEM_UTIL"
        else
          printf "    Free memory, reduce --max-len, or use --text-only for a multimodal model.\n"
        fi
        report_failed_startup "$cname"
        exit 1 ;;
      exit:oom)
        # The startup peak (torch.compile + CUDA-graph capture) overflowed the container cap. The
        # principled fix is --enforce-eager: it removes that peak entirely (no graph capture).
        if [[ "$attempt" -lt "$STARTUP_MAX_RETRIES" && "$enforce_eager" != "1" ]]; then
          attempt=$((attempt + 1)); enforce_eager=1; cudagraph_oomed=1
          info "Startup peak too big — retrying with --enforce-eager (no CUDA graphs; ~10-20% slower)."
          build_launch
          continue
        fi
        err "Startup peak exceeds the memory budget for ${model}, even with --enforce-eager."
        printf "    Reduce context (--max-len), free memory (spark stop <model>), or use a smaller model.\n"
        report_failed_startup "$cname"
        exit 1 ;;
      *)
        err "vLLM failed to start."
        report_failed_startup "$cname"
        exit 1 ;;
    esac
  done

  # Learn the real startup peak (exact cgroup high-water mark) and cache it for next time, so future
  # launches size the headroom / enforce-eager from a measured fact instead of a guess.
  if [[ "$serve_state" == "ready" ]]; then
    local measured
    measured=$(container_peak_gb "$cname")
    record_engine_memory "$cname"
    [[ -n "$measured" ]] && save_warmup_peak "$model" "$measured" "$enforce_eager" "$cudagraph_oomed"
  fi

  # A launch that never served is a failure: scripts act on the exit status. The container is alive
  # and not crash-looping (await_startup rules that out), so it may only be slow: leave it running,
  # keep its gateway route pending, and say so.
  if [[ "$serve_state" == "timeout" ]]; then
    local last_log
    printf "\n" >&2
    err "${cname} did not become ready within ${STARTUP_TIMEOUT}s — the model API never answered."
    last_log=$(docker logs --tail 1 "$cname" 2>&1 | tail -1 | cut -c1-200 || true)
    [[ -z "$last_log" ]] || printf "    ${DIM}Last log line: %s${NC}\n" "$last_log" >&2
    printf "    The container is still running (no crash, no restart) and was left running; it may still be loading.\n" >&2
    printf "    Follow: ${BOLD}spark logs %s${NC}  ·  Stop: ${BOLD}spark stop %s${NC}  ·  Wait longer: SPARK_STARTUP_TIMEOUT=<seconds>\n\n" "$instance" "$instance" >&2
    if [[ "${SPARK_SKIP_GATEWAY_REFRESH:-0}" != 1 ]]; then
      gateway_publish_model vllm "$route" 0 || true
    fi
    exit 1
  fi

  printf "\n  Container '${BOLD}%s${NC}' started." "$cname"
  case "$serve_state" in
    ready)
      printf " ${GREEN}✓ backend ready${NC}\n" ;;
    *)
      printf "\n  Logs: ${BOLD}spark logs %s${NC}  ·  Diagnose backend: ${DIM}curl localhost:%s/v1/models${NC}\n\n" "$instance" "$port" ;;
  esac

  if [[ "${SPARK_SKIP_GATEWAY_REFRESH:-0}" != 1 ]]; then
    gateway_publish_model vllm "$route" "$([[ "$serve_state" == ready ]] && printf 1 || printf 0)" || return 1
  fi

  if [[ "$tail_logs" == "1" ]]; then
    docker logs -f "$cname"
  fi
}

cmd_calibrate_help() {
  cat <<EOF

  ${BOLD}Usage:${NC} spark calibrate <model> [flags]

  ${BOLD}Flags:${NC}
    --passes <int>         Passes per configuration; default 5.
    --max-tokens <int>     Generated tokens per request; default 256.
    --max-num-seqs <int>   Candidate baseline concurrency; default inferred.
    --kv-cache-dtype <dt>  Include auto, bfloat16, or fp8 KV cache candidates.
    --port <int>           Benchmark API port; default auto-selects from 8000.
    --prompt <text>        Prompt used for calibration.
    --dry-run              Print candidate configs only.
    --force                Replace an already running instance during calibration.

EOF
}

CALIBRATION_CANDIDATE_SEEN=""
CALIBRATION_CANDIDATE_COUNT=0
calibration_add_candidate() {
  local label="$1" seqs="$2" mtp="$3" stream="$4" batched="$5" max_configs="${6:-5}" key
  [[ "$seqs" =~ ^[0-9]+$ && "$seqs" -gt 0 ]] || return 0
  [[ "$mtp" =~ ^(0|1)$ ]] || mtp=0
  key="${seqs}|${mtp}|${stream}|${batched}"
  [[ "$CALIBRATION_CANDIDATE_SEEN" == *"|${key}|"* ]] && return 0
  [[ "$CALIBRATION_CANDIDATE_COUNT" -ge "$max_configs" ]] && return 0
  CALIBRATION_CANDIDATE_SEEN="${CALIBRATION_CANDIDATE_SEEN}${key}|"
  CALIBRATION_CANDIDATE_COUNT=$((CALIBRATION_CANDIDATE_COUNT + 1))
  printf '%s\t%s\t%s\t%s\t%s\n' "$label" "$seqs" "$mtp" "$stream" "$batched"
}

calibration_candidate_rows() {
  local base_seqs="$1" max_configs="${SPARK_CALIBRATE_MAX_CONFIGS:-5}"
  [[ "$max_configs" =~ ^[0-9]+$ && "$max_configs" -gt 0 ]] || max_configs=5
  CALIBRATION_CANDIDATE_SEEN="|"; CALIBRATION_CANDIDATE_COUNT=0
  calibration_add_candidate "baseline" "$base_seqs" 0 "" "" "$max_configs"
  calibration_add_candidate "single-stream" 1 0 "" "" "$max_configs"
  calibration_add_candidate "c4" 4 0 "" "" "$max_configs"
  if [[ "${HAS_MTP:-false}" == "true" ]]; then
    calibration_add_candidate "mtp-c${base_seqs}" "$base_seqs" 1 "" 32768 "$max_configs"
    calibration_add_candidate "mtp-c1-stream64" 1 1 64 32768 "$max_configs"
  fi
}

calibrate_one_request() {
  local port="$1" model="$2" prompt="$3" max_tokens="$4" payload timeout
  timeout="${SPARK_CALIBRATE_REQUEST_TIMEOUT:-120}"
  [[ "$timeout" =~ ^[0-9]+$ && "$timeout" -gt 0 ]] || timeout=120
  payload=$(jq -nc --arg model "$model" --arg prompt "$prompt" --argjson max_tokens "$max_tokens" \
    '{model:$model,messages:[{role:"user",content:$prompt}],max_tokens:$max_tokens,temperature:0}')
  curl -sS --max-time "$timeout" -H 'Content-Type: application/json' -d "$payload" \
    "http://127.0.0.1:${port}/v1/chat/completions"
}

calibrate_measure_config() {
  local port="$1" model="$2" prompt="$3" max_tokens="$4" concurrency="$5" passes="$6"
  CALIBRATE_TPS=""
  if [[ -n "${SPARK_CALIBRATE_FAKE_TPS:-}" ]]; then
    local values idx
    read -r -a values <<< "$SPARK_CALIBRATE_FAKE_TPS"
    idx="${CALIBRATE_FAKE_INDEX:-0}"
    local last=$(( ${#values[@]} - 1 ))
    [[ "$last" -lt 0 ]] && last=0
    CALIBRATE_TPS="${values[$idx]:-${values[$last]:-0}}"
    CALIBRATE_FAKE_INDEX=$((idx + 1))
    return 0
  fi

  local pass i tmp start end seconds tokens total_tps=0 ok=0
  for ((pass = 1; pass <= passes; pass++)); do
    tmp=$(mktemp -d)
    start=$(python3 -c 'import time; print(time.perf_counter())')
    for ((i = 1; i <= concurrency; i++)); do
      calibrate_one_request "$port" "$model" "$prompt" "$max_tokens" > "${tmp}/${i}.json" 2>/dev/null &
    done
    wait
    end=$(python3 -c 'import time; print(time.perf_counter())')
    tokens=$(jq -s '[.[] | .usage.completion_tokens? // .usage.output_tokens? // 0] | add // 0' "${tmp}"/*.json 2>/dev/null || echo 0)
    seconds=$(awk -v s="$start" -v e="$end" 'BEGIN{ d=e-s; if(d<=0)d=0.001; printf "%.6f", d }')
    rm -rf "$tmp"
    if [[ "$tokens" =~ ^[0-9]+$ && "$tokens" -gt 0 ]]; then
      total_tps=$(awk -v t="$total_tps" -v tok="$tokens" -v sec="$seconds" 'BEGIN{ printf "%.4f", t + tok/sec }')
      ok=$((ok + 1))
    fi
  done
  [[ "$ok" -gt 0 ]] || return 1
  CALIBRATE_TPS=$(awk -v t="$total_tps" -v n="$ok" 'BEGIN{ printf "%.2f", t/n }')
}

cmd_calibrate() {
  local model="" passes=5 max_tokens=256 port="" prompt="Write a concise technical explanation of GPU inference scheduling." kv_dtype=""
  local dry_run=0 force=0 max_num_seqs=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --passes) [[ $# -ge 2 ]] || die "Missing value for --passes"; passes="$2"; shift 2 ;;
      --max-tokens) [[ $# -ge 2 ]] || die "Missing value for --max-tokens"; max_tokens="$2"; shift 2 ;;
      --max-num-seqs) [[ $# -ge 2 ]] || die "Missing value for --max-num-seqs"; max_num_seqs="$2"; shift 2 ;;
      --kv-cache-dtype) [[ $# -ge 2 ]] || die "Missing value for --kv-cache-dtype"; kv_dtype="$2"; shift 2 ;;
      --port) [[ $# -ge 2 ]] || die "Missing value for --port"; port="$2"; shift 2 ;;
      --prompt) [[ $# -ge 2 ]] || die "Missing value for --prompt"; prompt="$2"; shift 2 ;;
      --dry-run) dry_run=1; shift ;;
      --force) force=1; shift ;;
      -h|--help) cmd_calibrate_help; return 0 ;;
      -*) die "Unknown flag: $1" "Run 'spark calibrate --help' for usage" ;;
      *) [[ -z "$model" ]] || die "Only one model can be specified"; model="$1"; shift ;;
    esac
  done

  [[ -z "$model" ]] && die "No model specified" "Usage: spark calibrate <model> [flags]"
  validate_model_ref_for_backend "$model"
  [[ "$BACKEND" == "vllm" ]] || die "Calibration is only available for vLLM models"
  is_safe_model_ref "$model" || die "Invalid model reference: $model" "Use a HuggingFace model like org/name"
  is_positive_int "$passes" || die "Invalid --passes value: $passes"
  is_positive_int "$max_tokens" || die "Invalid --max-tokens value: $max_tokens"
  [[ -z "$max_num_seqs" ]] || is_positive_int "$max_num_seqs" || die "Invalid --max-num-seqs value: $max_num_seqs"
  [[ -z "$port" ]] || is_port "$port" || die "Invalid --port value: $port"
  [[ -z "$kv_dtype" || "$kv_dtype" =~ ^(auto|bfloat16|fp8)$ ]] || die "Invalid --kv-cache-dtype value: $kv_dtype" "Expected: auto, bfloat16, or fp8"

  # Calibration launches (and finally removes) the model's default instance;
  # other named instances of the model are left alone.
  local cname existing model_path base_seqs candidates calibration_instance
  calibration_instance=$(default_instance_name "$model")
  cname=$(container_name_for_model "$model")
  existing=$(container_for_instance "$calibration_instance" 2>/dev/null || true)
  if [[ -n "$existing" && "$force" != "1" ]]; then
    die "Model '${model}' is already running as instance '${calibration_instance}'" "Stop it first, or rerun calibration with --force"
  fi
  model_path=$(resolve_model_path "$model") || die "Model '${model}' not found in HF cache" "Download it first: spark pull ${model}"

  KV_CACHE_DTYPE="${kv_dtype:-auto}"
  REGEN_PROFILE="${REGEN_PROFILE:-0}"
  profile_model "$model" "$model_path"
  [[ -n "$kv_dtype" ]] && KV_CACHE_DTYPE="$kv_dtype"
  recompute_memory "${model_path}/config.json"
  auto_fit_context_to_budget "$cname" "${model_path}/config.json"
  load_launch_calibration "$model"
  base_seqs="${max_num_seqs:-$(resolve_default_max_num_seqs)}"
  candidates="$(calibration_candidate_rows "$base_seqs")"
  [[ -n "$candidates" ]] || die "No calibration candidates generated"

  printf "\n  Calibration candidates for %s (ctx %s, KV %s):\n" "$model" "$MAX_MODEL_LEN" "$KV_CACHE_DTYPE"
  printf '%s\n' "$candidates" | awk -F'\t' '{printf "    - %s: seqs=%s mtp=%s stream=%s batched=%s\n",$1,$2,$3,($4==""?"auto":$4),($5==""?"auto":$5)}'
  if [[ "$dry_run" == "1" ]]; then
    printf "\n"
    return 0
  fi

  port="${port:-$(next_free_port "$DEFAULT_PORT")}"
  local results_file best_json="" best_tps=0 label seqs mtp stream batched tps stream_json batched_json
  results_file=$(mktemp)
  while IFS=$'\t' read -r label seqs mtp stream batched; do
    printf "\n  Calibrating %s...\n" "$label"
    if ! (
      export SPARK_IGNORE_CALIBRATION=1
      export MTP_ENABLED="$mtp"
      [[ -n "$stream" ]] && export SPARK_STREAM_INTERVAL="$stream"
      [[ -n "$batched" ]] && export SPARK_MAX_NUM_BATCHED_TOKENS="$batched" SPARK_MTP_MAX_NUM_BATCHED_TOKENS="$batched"
      if [[ -n "$kv_dtype" ]]; then
        cmd_run "$model" --name "$calibration_instance" --force --port "$port" --max-num-seqs "$seqs" --kv-cache-dtype "$kv_dtype"
      else
        cmd_run "$model" --name "$calibration_instance" --force --port "$port" --max-num-seqs "$seqs"
      fi
    ); then
      docker rm -f "$cname" >/dev/null 2>&1 || true
      warn "Launch failed for ${label}; skipping"
      continue
    fi
    calibrate_measure_config "$port" "$model" "$prompt" "$max_tokens" "$seqs" "$passes" || {
      docker rm -f "$cname" >/dev/null 2>&1 || true
      warn "Calibration failed for ${label}; skipping"
      continue
    }
    tps="$CALIBRATE_TPS"
    docker rm -f "$cname" >/dev/null 2>&1 || true
    stream_json="null"; [[ "$stream" =~ ^[0-9]+$ ]] && stream_json="$stream"
    batched_json="null"; [[ "$batched" =~ ^[0-9]+$ ]] && batched_json="$batched"
    local row
    row=$(jq -nc --arg label "$label" --arg kv "$KV_CACHE_DTYPE" \
      --argjson tps "$tps" --argjson seqs "$seqs" --argjson mtp "$mtp" \
      --argjson stream "$stream_json" --argjson batched "$batched_json" \
      '{label:$label,tokens_per_second:$tps,max_num_seqs:$seqs,mtp_enabled:$mtp,
        stream_interval:$stream,max_num_batched_tokens:$batched,kv_cache_dtype:$kv}')
    printf '%s\n' "$row" >> "$results_file"
    printf "    %.2f tok/s\n" "$tps"
    if awk -v n="$tps" -v b="$best_tps" 'BEGIN{ exit !(n > b) }'; then
      best_tps="$tps"
      best_json="$row"
    fi
  done <<< "$candidates"

  [[ -n "$best_json" ]] || { rm -f "$results_file"; die "Calibration produced no valid measurements"; }
  local results_json
  results_json=$(jq -s '.' "$results_file")
  rm -f "$results_file"
  save_launch_calibration "$model" "$best_json" "$results_json" || die "Could not save calibration"
  info "Calibration saved: ${best_tps} tok/s. Future spark run uses this config unless overridden."
}

# Is the local Ollama service answering on :11434?
ollama_reachable() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 2 http://localhost:11434/api/version >/dev/null 2>&1
  else
    ollama list >/dev/null 2>&1
  fi
}

# Best-effort human-readable size of a pulled Ollama model (advisory only).
ollama_model_size() {
  ollama list 2>/dev/null | awk -v m="$1" 'NR>1 && $1==m {print $3" "$4; exit}'
}

# Model weights size in GiB, parsed from `ollama list` (e.g. "18 GB" -> 18.0).
ollama_weights_gb() {
  local s; s=$(ollama_model_size "$1")
  awk -v s="$s" 'BEGIN{ n=s+0; if (s ~ /[Mm]B/) n=n/1024; else if (s ~ /[Tt]B/) n=n*1024; printf "%.1f", n }'
}

# Estimate KV cache (GiB) for an Ollama model at `ctx` tokens, parsing the GGUF metadata
# that `ollama show` prints. Echoes a number, or nothing if the fields aren't available.
ollama_arch_kv() {
  local m="$1" ctx="$2" info layers kvh kdim
  info=$(ollama show "$m" 2>/dev/null) || return 0
  layers=$(printf '%s\n' "$info" | grep -iE 'block_count'   | grep -oE '[0-9]+' | head -1)
  kvh=$(printf '%s\n' "$info"    | grep -iE 'head_count_kv' | grep -oE '[0-9]+' | head -1)
  kdim=$(printf '%s\n' "$info"   | grep -iE 'key_length|head_dim' | grep -oE '[0-9]+' | head -1)
  is_positive_int "$layers" && is_positive_int "$kvh" && is_positive_int "$kdim" || return 0
  awk -v L="$layers" -v H="$kvh" -v D="$kdim" -v T="$ctx" 'BEGIN{ printf "%.1f", (2*L*H*D*2*T)/1073741824 }'
}

# Ollama (native) — used on Apple Silicon and CPU hosts. Reads cmd_run's flag locals.
# Ollama multiplexes models on one port (11434) and loads them on demand, so there is
# no per-model container, port, or GPU-memory fraction; it manages memory itself.
run_backend_ollama() {
  is_ollama_ref "$model" || die "Invalid model reference: $model" "Use an Ollama model like 'qwen3:30b' or 'hf.co/<repo>:Q4_K_M'"

  # vLLM-only flags don't apply here — warn instead of silently ignoring them.
  local ignored=()
  [[ -n "$mem" ]]      && ignored+=(--mem)
  [[ -n "$max_len" ]]  && ignored+=(--max-len)
  [[ -n "$kv_dtype" ]] && ignored+=(--kv-cache-dtype)
  [[ -n "$port" ]]     && ignored+=(--port)
  [[ ${#ignored[@]} -gt 0 ]] && warn "Ignoring vLLM-only flag(s) on the Ollama backend: ${ignored[*]}"

  if [[ "$dry_run" == "1" ]]; then
    printf "\n  ${BOLD}%s${NC}  ${DIM}(ollama)${NC}\n" "$model"
    printf "    Engine:    Ollama (manages memory automatically; %s GB total)\n" "$TOTAL_MEM_GB"
    printf "    Route:     gateway ${BOLD}ollama_chat/%s${NC} → http://localhost:11434\n" "$model"
    printf "${DIM}# Commands that would run:${NC}\n"
    printf "ollama pull %s\n" "$model"
    printf "spark gateway add ollama\n\n"
    return 0
  fi

  gateway_prepare_runtime ollama || return 1
  command -v ollama >/dev/null 2>&1 || die "Ollama is not installed" "Set up this machine first: spark setup"
  ollama_reachable || warn "Ollama service not reachable on :11434 — is it running? (try: ollama serve)"

  # Pull unless already present (or --no-pull).
  if ollama list 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$model"; then
    info "Model '${model}' already pulled"
  elif [[ "$no_pull" == "1" ]]; then
    die "Model '${model}' is not pulled" "Remove --no-pull, or run: ollama pull ${model}"
  else
    printf "  Pulling ${BOLD}%s${NC} with Ollama...\n" "$model"
    ollama pull "$model" || die "ollama pull failed for ${model}"
  fi

  local osize
  osize=$(ollama_model_size "$model")
  [[ -n "$osize" ]] && printf "  ${DIM}Size: %s (Ollama loads on demand)${NC}\n" "$osize"

  # Advisory capacity estimate at Ollama's default context (num_ctx 4096). Ollama offloads
  # layers to CPU if it doesn't fit (it doesn't fail), so this warns + confirms, not blocks.
  local ow okv oest
  ow=$(ollama_weights_gb "$model")
  okv=$(ollama_arch_kv "$model" 4096)
  if [[ -n "$okv" ]]; then
    oest=$(awk -v w="$ow" -v k="$okv" 'BEGIN{ printf "%.1f", (w+k)*1.05 }')
  else
    oest=$(awk -v w="$ow" 'BEGIN{ printf "%.1f", w*1.15 }')   # KV unknown — weights + cushion
  fi
  if awk -v e="$oest" -v b="$BUDGET_GB" 'BEGIN{ exit !(b > 0 && e > b) }'; then
    warn "Estimated ~${oest} GB at 4096 ctx, above ~${BUDGET_GB} GB usable — Ollama will offload layers to CPU (slower)."
    if ! confirm "Continue anyway?"; then
      printf "    Aborted. Model stays downloaded; free memory or use a smaller model.\n"
      exit 0
    fi
  fi

  gateway_register_ollama "$model" || return 1
  if [[ "${SPARK_SKIP_GATEWAY_REFRESH:-0}" != 1 ]]; then
    gateway_publish_model ollama "$model" "$([[ "$no_wait" == 1 ]] && printf 0 || printf 1)" || return 1
  fi

  [[ "$tail_logs" == "1" ]] && warn "--tail has no effect on the Ollama backend (Ollama runs as a shared service)"
  return 0
}

# Print the per-model memory accounting + machine-level totals.
print_memory_plan() {
  local model="$1" cname="$2" port="$3" reserved="$4" free="$5"
  local type_desc="Text"
  [[ "${IS_MULTIMODAL:-false}" == "true" ]] && type_desc="Multimodal"

  printf "\n  ${BOLD}%s${NC}  ${DIM}(%s)${NC}\n" "$model" "$cname"
  printf "    Type:      %s\n" "$type_desc"
  printf "    Context:   %s tokens" "$MAX_MODEL_LEN"
  [[ "$KV_CACHE_DTYPE" == "fp8" ]] && printf "  (KV cache: fp8)"
  printf "\n"
  printf "    Weights:   %s GB\n" "$WEIGHTS_GB"
  printf "    KV cache:  %s GB\n" "$KV_GB"
  printf "    ${BOLD}Need:${NC}      %s GB  →  --gpu-memory-utilization %s\n" "$NEED_GB" "$GPU_MEM_UTIL"
  [[ -n "${mem_limit_mib:-}" ]] && printf "    Limit:     %s MiB  (cgroup cap = NEED + %s GB warmup headroom)\n" "$mem_limit_mib" "${headroom_gb:-?}"
  [[ -n "${seqs:-}" ]] && printf "    Concur.:   %s requests  (max-num-seqs)\n" "$seqs"
  [[ "${enforce_eager:-0}" == "1" ]] && printf "    Eager:     on  (CUDA graphs disabled — smaller startup peak)\n"
  printf "    API:       http://localhost:%s/v1\n" "$port"
  [[ -n "$REASONING_PARSER" ]] && printf "    Reasoning: %s parser\n" "$REASONING_PARSER"
  if [[ "$ACCEL" == "cuda-discrete" ]]; then
    printf "    ${DIM}GPU:       %s GB VRAM · %s headroom · %s reserved by models · %s free${NC}\n" \
      "$TOTAL_MEM_GB" "$OS_RESERVE_GB" "$reserved" "$free"
  else
    printf "    ${DIM}Machine:   %s GB total · %s OS-reserved · %s reserved by models · %s free${NC}\n" \
      "$TOTAL_MEM_GB" "$OS_RESERVE_GB" "$reserved" "$free"
  fi
  if [[ "$MEM_DETECT_FALLBACK" == "1" ]]; then
    warn "Could not read system memory — using fallback ${TOTAL_MEM_GB} GB (set SPARK_TOTAL_MEM_GB to correct)"
  fi
  return 0
}

# Stop one managed container by name; print the freed reservation.
stop_one_container() {
  local name="$1"
  local need
  need=$(docker inspect "$name" --format '{{ index .Config.Labels "spark.need_gb" }}' 2>/dev/null || echo "")
  docker stop "$name" >/dev/null 2>&1
  docker rm "$name" >/dev/null 2>&1 || true
  if [[ "$need" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    info "Stopped ${name} (freed ${need} GB)"
  else
    info "Stopped ${name}"
  fi
}

# spark stop [<model>|--all] — no arg stops the only running model, the OCR aside.
# spark stop on the Ollama backend: unload models from memory (Ollama keeps them on disk).
cmd_stop_ollama() {
  local target="$1" m loaded=()
  command -v ollama >/dev/null 2>&1 || die "Ollama is not installed"
  while read -r m; do [[ -n "$m" ]] && loaded+=("$m"); done < <(ollama ps 2>/dev/null | awk 'NR>1{print $1}')

  if [[ "$target" == "--all" ]]; then
    [[ ${#loaded[@]} -eq 0 ]] && { warn "No models loaded"; return 0; }
    for m in "${loaded[@]}"; do ollama stop "$m" >/dev/null 2>&1 && info "Unloaded ${m}"; done
  elif [[ -n "$target" ]]; then
    if ollama stop "$target" >/dev/null 2>&1; then info "Unloaded ${target}"; else warn "Model '${target}' was not loaded"; fi
  elif [[ ${#loaded[@]} -eq 0 ]]; then
    warn "No models loaded"
  elif [[ ${#loaded[@]} -gt 1 ]]; then
    err "Multiple models loaded — specify which to stop"
    printf "    %s\n" "$(IFS=', '; echo "${loaded[*]}")"
    exit 1
  else
    ollama stop "${loaded[0]}" >/dev/null 2>&1 && info "Unloaded ${loaded[0]}"
  fi
}

# A command without a model argument found only the OCR: name it, do not act.
warn_only_ocr_running() {
  warn "Only the OCR model is running. Name it explicitly: spark ${1} $(list_managed_containers | awk -F '\t' 'NR == 1 { print $7 }')"
}

cmd_stop() {
  local target="${1:-}"
  local refresh_gateway=1
  [[ "${SPARK_SKIP_GATEWAY_REFRESH:-0}" == "1" ]] && refresh_gateway=0

  if [[ "$BACKEND" == "ollama" ]]; then
    local loaded_before
    loaded_before=$(ollama ps 2>/dev/null | awk 'NR>1{print $1}')
    cmd_stop_ollama "$target" || return 1
    gateway_forget_ollama "$target" "$loaded_before" || return 1
    if [[ "$refresh_gateway" == 1 ]] && gateway_running_state; then gateway_sync; fi
    return
  fi

  # Collect running managed containers.
  local names=()
  while IFS=$'\t' read -r name _; do
    [[ -n "$name" ]] && names+=("$name")
  done < <(list_managed_containers)
  # Include a legacy/unlabelled spark-vllm container if present.
  if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^${CONTAINER_NAME}$"; then
    local seen=0 n
    for n in "${names[@]:-}"; do [[ "$n" == "$CONTAINER_NAME" ]] && seen=1; done
    [[ "$seen" -eq 0 ]] && names+=("$CONTAINER_NAME")
  fi

  if [[ ${#names[@]} -eq 0 ]]; then
    warn "No running models"
    return 0
  fi

  if [[ "$target" == "--all" ]]; then
    local n
    for n in "${names[@]}"; do stop_one_container "$n"; done
  elif [[ -n "$target" ]]; then
    local name n
    # Exact match only: an instance name, a container name, or a model id with
    # one running instance. Never the slug of the target: it can name another
    # instance of the same model.
    die_if_ambiguous_ref "$target"
    name=$(container_for_ref "$target" || true)
    if [[ -z "$name" ]]; then
      # The legacy unlabelled container, by its exact name.
      for n in "${names[@]}"; do [[ "$n" == "$target" ]] && name="$n"; done
    fi
    [[ -n "$name" ]] || die_no_running_instance "$target"
    stop_one_container "$name"
  else
    # No argument: only safe when exactly one model is running. The OCR runs on
    # every server, so it neither counts nor is ever stopped by omission.
    local n
    local -a candidates=()
    for n in "${names[@]}"; do
      [[ "$(model_api_kind "$n")" == ocr ]] || candidates+=("$n")
    done
    if [[ ${#candidates[@]} -eq 0 ]]; then
      warn_only_ocr_running stop
      return 0
    fi
    if [[ ${#candidates[@]} -gt 1 ]]; then
      err "Multiple models running — specify which to stop"
      printf "    %s\n" "$(IFS=', '; echo "${candidates[*]}")"
      printf "    Stop one: ${BOLD}spark stop <instance|model>${NC}   ·   Stop all: ${BOLD}spark stop --all${NC}\n"
      exit 1
    fi
    stop_one_container "${candidates[0]}"
  fi

  # Refresh the gateway so its routing reflects the remaining models.
  if [[ "$refresh_gateway" == "1" ]] && docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^${GATEWAY_CONTAINER}$"; then
    gateway_restart
  fi
}

cmd_down() {
  [[ $# -eq 0 ]] || die "Usage: spark down"
  printf "\n  ${BOLD}spark down${NC}\n\n"
  gateway_stop
  SPARK_SKIP_GATEWAY_REFRESH=1 cmd_stop --all
  info "Spark services stopped"
}

cmd_pull() {
  local model="" revision="" launch_ref="" bundle_revision=""
  local BUNDLE_TARGET_REVISION=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --revision) [[ $# -ge 2 ]] || die "Missing value for --revision"; revision="$2"; shift 2 ;;
      -h|--help) printf 'Usage: spark pull <model|bundle> [--revision <commit>]\n'; return 0 ;;
      -*) die "Unknown pull flag: $1" ;;
      *) [[ -z "$model" ]] || die "Only one pull target can be specified"; model="$1"; shift ;;
    esac
  done
  [[ -n "$model" ]] || die "No model specified" "Usage: spark pull <model|bundle> [--revision <commit>]"
  [[ -z "$revision" || "$revision" =~ ^[A-Fa-f0-9]{7,64}$ ]] || die "--revision must be an immutable commit hash"
  launch_ref="$model"
  if bundle_resolve "$model"; then
    [[ "$BACKEND" == vllm ]] || die "Model bundles require the vLLM backend"
    bundle_validate_dir "$BUNDLE_PATH" || die "Invalid bundle: $model"
    bundle_revision=$(jq -r '.defaults.target_model.revision' "${BUNDLE_PATH}/bundle.json")
    [[ -z "$revision" || "$revision" == "$bundle_revision" ]] || die "--revision differs from the bundle's pinned revision"
    revision="$bundle_revision"
    model=$(jq -r '.defaults.target_model.id' "${BUNDLE_PATH}/bundle.json")
  fi
  validate_model_ref_for_backend "$model"

  if [[ "$BACKEND" == "ollama" ]]; then
    [[ -z "$revision" ]] || die "--revision is only supported for HuggingFace models"
    is_ollama_ref "$model" || die "Invalid model reference: $model" "Use an Ollama model like 'qwen3:30b'"
    command -v ollama >/dev/null 2>&1 || die "Ollama is not installed" "Set up this machine first: spark setup"
    printf "\n  Pulling %s with Ollama...\n\n" "$model"
    ollama pull "$model"
    printf "\n"
    info "Ready. Run: spark run ${model}"
    printf "\n"
    return 0
  fi

  is_safe_model_ref "$model" || die "Invalid model reference: $model" "Use a HuggingFace model like org/name"
  BUNDLE_TARGET_REVISION="$revision"
  printf "\n  Downloading %s...\n\n" "$model"
  local -a download=(hf download "$model")
  [[ -z "$revision" ]] || download+=(--revision "$revision")
  "${download[@]}"
  local model_path
  if model_path=$(resolve_model_path "$model" "$revision" 2>/dev/null); then
    REGEN_PROFILE=1
    KV_CACHE_DTYPE="auto"
    profile_model "$model" "$model_path" || warn "Downloaded, but profile refresh failed; run with --regen-profile if needed"
  else
    warn "Downloaded, but no complete local snapshot was found for profiling"
  fi
  printf "\n"
  info "Ready. Run: spark run ${launch_ref}"
  printf "\n"
}

MODEL_LIST_MODELS=()
MODEL_LIST_SIZES=()
MODEL_LIST_AGES=()
MODEL_LIST_BYTES=()
MODEL_LIST_STATUS=()

model_cache_complete() {
  local model_dir="$1" snapshot has_snapshot=0
  [[ -d "${model_dir}/snapshots" ]] || return 1
  for snapshot in "${model_dir}/snapshots"/*; do
    [[ -d "$snapshot" ]] || continue
    has_snapshot=1
    find "$snapshot" \( -name '*.incomplete' -o -name '*.lock' \) -print -quit 2>/dev/null | grep -q . && continue
    find -L "$snapshot" -type l -print -quit 2>/dev/null | grep -q . && continue
    find -L "$snapshot" -maxdepth 1 -type f \
      \( -name '*.safetensors' -o -name '*.bin' -o -name '*.gguf' -o -name '*.pt' -o -name '*.pth' \) \
      -print -quit 2>/dev/null | grep -q . && return 0
  done
  [[ "$has_snapshot" == "1" ]] || return 1
  ! find "$model_dir" \( -name '*.incomplete' -o -name '*.lock' \) -print -quit 2>/dev/null | grep -q .
}

collect_downloaded_models() {
  MODEL_LIST_MODELS=()
  MODEL_LIST_SIZES=()
  MODEL_LIST_AGES=()
  MODEL_LIST_BYTES=()
  MODEL_LIST_STATUS=()
  local cache_dir="${HF_CACHE_DIR}/hub"
  [[ -d "$cache_dir" ]] || return 0

  local model_dir dirname model_name size_bytes size_gb mod_time age now diff status
  for model_dir in "$cache_dir"/models--*; do
    [[ -d "$model_dir" ]] || continue
    dirname=$(basename "$model_dir")
    model_name=$(echo "$dirname" | sed 's/^models--//' | sed 's/--/\//g')
    size_bytes=$(du -sb "$model_dir" 2>/dev/null | awk '{print $1}' || \
                 du -sk "$model_dir" 2>/dev/null | awk '{print $1 * 1024}')
    size_gb=$(awk "BEGIN {printf \"%.1f GB\", ${size_bytes:-0}/1073741824}")
    mod_time=$(find "$model_dir" -maxdepth 2 -type f -printf '%T@\n' 2>/dev/null | sort -rn | head -1 || \
               stat -f%m "$model_dir" 2>/dev/null || echo "0")
    age="unknown"
    if [[ -n "$mod_time" && "$mod_time" != "0" ]]; then
      now=$(date +%s)
      diff=$(( now - ${mod_time%.*} ))
      if (( diff < 86400 )); then
        age="today"
      elif (( diff < 172800 )); then
        age="yesterday"
      elif (( diff < 604800 )); then
        age="$(( diff / 86400 )) days ago"
      else
        age="$(( diff / 604800 )) weeks ago"
      fi
    fi
    if model_cache_complete "$model_dir"; then status="complete"; else status="partial"; fi
    MODEL_LIST_MODELS+=("$model_name")
    MODEL_LIST_SIZES+=("$size_gb")
    MODEL_LIST_AGES+=("$age")
    MODEL_LIST_BYTES+=("${size_bytes:-0}")
    MODEL_LIST_STATUS+=("$status")
  done
}

cmd_list() {
  printf "\n"
  collect_downloaded_models
  if [[ ${#MODEL_LIST_MODELS[@]} -eq 0 ]]; then
    warn "No models downloaded yet"
    printf "    Download one with: spark pull <model>\n\n"
    return 0
  fi

  printf "  ${BOLD}%-45s %-10s %-10s %s${NC}\n" "MODEL" "SIZE" "STATUS" "UPDATED"
  local total_size=0 i
  for i in "${!MODEL_LIST_MODELS[@]}"; do
    printf "  %-45s %-10s %-10s %s\n" "${MODEL_LIST_MODELS[$i]}" "${MODEL_LIST_SIZES[$i]}" "${MODEL_LIST_STATUS[$i]}" "${MODEL_LIST_AGES[$i]}"
    total_size=$(( total_size + ${MODEL_LIST_BYTES[$i]:-0} ))
  done
  local total_gb
  total_gb=$(awk "BEGIN {printf \"%.1f\", ${total_size}/1073741824}")
  printf "\n  Total: %s GB in %d model(s)\n" "$total_gb" "${#MODEL_LIST_MODELS[@]}"
  printf "\n"
}

cmd_rm() {
  [[ "$#" -eq 0 ]] && die "No model specified" "Usage: spark rm <model> [model...]"

  local model model_dir size i
  local models=("$@")
  local model_dirs=()
  local sizes=()

  for model in "${models[@]}"; do
    is_safe_model_ref "$model" || die "Invalid model reference: $model" "Use a HuggingFace model like org/name"
    model_dir="$(model_cache_dir "$model")"
    if [[ ! -d "$model_dir" ]]; then
      die "Model '${model}' not found in cache"
    fi
    size=$(du -sh "$model_dir" 2>/dev/null | awk '{print $1}')
    model_dirs+=("$model_dir")
    sizes+=("${size:-unknown size}")
  done

  if [[ "${#models[@]}" -eq 1 ]]; then
    if ! confirm "Remove ${models[0]} (${sizes[0]})? This cannot be undone."; then
      warn "Cancelled"
      return 0
    fi
  else
    printf "\n  Models to remove:\n"
    for i in "${!models[@]}"; do
      printf "    - %s (%s)\n" "${models[$i]}" "${sizes[$i]}"
    done
    if ! confirm "Remove ${#models[@]} models? This cannot be undone."; then
      warn "Cancelled"
      return 0
    fi
  fi

  local failed=0 rm_out
  for i in "${!models[@]}"; do
    rm_out=""
    if rm_out=$(rm -rf "${model_dirs[$i]}" 2>&1); then
      info "Removed ${models[$i]}"
    else
      failed=1
      err "Failed to remove ${models[$i]}"
      [[ -n "$rm_out" ]] && printf "    %s\n" "$rm_out"
      printf "    Cache path: %s\n" "${model_dirs[$i]}"
      printf "    Fix ownership/permissions manually, then retry.\n"
    fi
  done
  return "$failed"
}

# Human uptime for a running container.
container_uptime() {
  local name="$1" started_at
  started_at=$(docker inspect "$name" --format '{{.State.StartedAt}}' 2>/dev/null || echo "")
  if [[ -n "$started_at" ]]; then
    local start_epoch now_epoch diff_s
    start_epoch=$(date -d "$started_at" +%s 2>/dev/null || date -jf "%Y-%m-%dT%H:%M:%S" "${started_at%%.*}" +%s 2>/dev/null || echo "0")
    now_epoch=$(date +%s)
    diff_s=$(( now_epoch - start_epoch ))
    printf '%dh %dm' "$(( diff_s / 3600 ))" "$(( (diff_s % 3600) / 60 ))"
  else
    printf 'unknown'
  fi
}

status_json_escape() {
  local s="$1"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  printf '%s' "$s"
}

status_json_number() {
  local value="${1:-}"
  if [[ "$value" =~ ^[0-9]+([.][0-9]+)?$ ]]; then printf '%s' "$value"; else printf 'null'; fi
}

container_age_seconds() {
  local name="$1" started_at start_epoch now_epoch
  started_at=$(docker inspect "$name" --format '{{.State.StartedAt}}' 2>/dev/null || true)
  [[ -n "$started_at" ]] || return 1
  start_epoch=$(date -d "$started_at" +%s 2>/dev/null || date -jf "%Y-%m-%dT%H:%M:%S" "${started_at%%.*}" +%s 2>/dev/null || true)
  [[ "$start_epoch" =~ ^[0-9]+$ ]] || return 1
  now_epoch=$(date +%s)
  printf '%s\n' "$(( now_epoch - start_epoch ))"
}

model_api_ready() {
  local port="$1" kind="${2:-chat}"
  if [[ "$kind" == systemone ]]; then
    curl -fsS --max-time 2 "http://127.0.0.1:${port}/health" >/dev/null 2>&1 || return 1
  fi
  curl -fsS --max-time 2 "http://127.0.0.1:${port}/v1/models" >/dev/null 2>&1
}

gateway_api_ready() {
  gateway_running_state || return 1
  gateway_curl -fsS --max-time 2 "http://127.0.0.1:$(gateway_configured_port)/v1/models" >/dev/null 2>&1
}

gateway_model_routed() {
  local engine="$1" model="$2" id out
  id="$(gateway_model_prefix "$engine" "$model")/${model}" || return 1
  out=$(gateway_curl -fsS --max-time 2 "http://127.0.0.1:$(gateway_configured_port)/v1/models" 2>/dev/null) || return 1
  if command -v jq >/dev/null 2>&1; then
    printf '%s\n' "$out" | jq -e --arg id "$id" 'any(.data[]?; .id == $id)' >/dev/null 2>&1
  else
    printf '%s\n' "$out" | grep -Fq "\"id\":\"${id}\""
  fi
}

status_model_runtime_state() {
  local name="$1" port="$2" age
  model_api_ready "$port" "$(model_api_kind "$name")" && { printf 'ready\n'; return 0; }
  age=$(container_age_seconds "$name" 2>/dev/null || true)
  if [[ "$age" =~ ^[0-9]+$ && "$age" -lt 600 ]]; then printf 'starting\n'; else printf 'unhealthy\n'; fi
  return 1
}

# Ready to chat. The OCR runs on every server, so on its own it is not enough.
status_operational() {
  local name model port rest ready=0
  docker_running || return 1
  gateway_api_ready || return 1
  if [[ "$BACKEND" == "ollama" ]]; then
    ollama_reachable || return 1
    while IFS= read -r model; do
      [[ -n "$model" ]] && gateway_model_routed ollama "$model" && ready=1
    done < <(ollama ps 2>/dev/null | awk 'NR>1{print $1}' || true)
    [[ "$ready" == "1" ]]
    return $?
  fi
  local need wt kv instance route
  while IFS=$'\t' read -r name model port need wt kv instance route; do
    [[ -n "$name" ]] && model_api_ready "$port" "$(model_api_kind "$name")" && gateway_model_routed vllm "${route:-$model}" && ready=1
  done < <(list_containers_except_ocr)
  [[ "$ready" == "1" ]]
}

status_models_json() {
  local first=1 name model port need wt kv instance route state now pk routed loaded_ollama api prefix
  printf '['
  if [[ "$BACKEND" == "ollama" ]]; then
    loaded_ollama=$(ollama ps 2>/dev/null | awk 'NR>1{print $1}' || true)
    while IFS= read -r model; do
      [[ -n "$model" ]] || continue
      [[ "$first" == "1" ]] || printf ','
      first=0
      state=pending
      if printf '%s\n' "$loaded_ollama" | grep -Fxq "$model"; then if ollama_reachable; then state=ready; else state=unhealthy; fi; fi
      if gateway_model_routed ollama "$model"; then routed=true; else routed=false; fi
      printf '{"name":"%s","engine":"ollama","state":"%s","endpoint":"http://localhost:11434/api","gateway_model":"ollama_chat/%s","gateway_routed":%s}' \
        "$(status_json_escape "$model")" "$state" "$(status_json_escape "$model")" "$routed"
    done < <({ printf '%s\n' "$loaded_ollama"; gateway_load_config | jq -r '.providers.ollama.models[]?'; } | sed '/^$/d' | sort -u)
  else
    while IFS=$'\t' read -r name model port need wt kv instance route; do
      [[ -n "$name" ]] || continue
      [[ "$first" == "1" ]] || printf ','
      first=0
      route="${route:-$model}"
      state=$(status_model_runtime_state "$name" "$port" || true)
      if gateway_model_routed vllm "$route"; then routed=true; else routed=false; fi
      now=$(container_current_gb "$name"); pk=$(container_peak_gb "$name")
      api=$(model_api_kind "$name"); prefix=vllm
      [[ "$api" != systemone ]] || prefix=systemone
      printf '{"name":"%s","model":"%s","instance":"%s","container":"%s","config":"%s","engine":"vllm","api":"%s","state":"%s","endpoint":"http://localhost:%s%s","gateway_model":"%s/%s","gateway_routed":%s,"reserved_gb":%s,"live_gb":%s,"peak_gb":%s,"live_memory_scope":"cgroup","engine_memory":%s}' \
        "$(status_json_escape "${model:-unknown}")" "$(status_json_escape "${model:-unknown}")" \
        "$(status_json_escape "${instance:-}")" "$(status_json_escape "$name")" \
        "$(status_json_escape "$(container_config_descriptor "$name")")" \
        "$api" "$state" "$(status_json_escape "$port")" "$(model_api_path "$api")" "$prefix" \
        "$(status_json_escape "${route:-unknown}")" "$routed" "$(status_json_number "$need")" \
        "$(status_json_number "$now")" "$(status_json_number "$pk")" "$(engine_memory_json "$name")"
    done < <(list_managed_containers)
  fi
  printf ']'
}

cmd_status_json() {
  local ok=false gateway_state=stopped models
  status_operational && ok=true
  if gateway_api_ready; then gateway_state=ready; elif gateway_running_state; then gateway_state=not-ready; fi
  models=$(status_models_json)
  printf '{"ok":%s,"backend":"%s","docker":"%s","gateway":{"state":"%s","port":%s,"endpoint":"http://localhost:%s/v1","authentication":"%s","providers":%s,"access":%s},"models":%s}\n' \
    "$ok" "$(status_json_escape "$BACKEND")" "$(docker_running && printf running || printf stopped)" \
    "$gateway_state" "$(status_json_number "$(gateway_configured_port)")" "$(gateway_configured_port)" \
    "$(gateway_auth_ready && printf configured || printf migration-required)" "$(gateway_provider_status_json)" "$(gateway_access_json)" "$models"
  [[ "$ok" == "true" ]]
}

# spark status on the Ollama backend: list pulled + loaded models and the gateway route.
print_system_overview() {
  printf "  ${BOLD}System${NC}\n"
  dashboard_row ok "spark" "v${VERSION}"
  dashboard_row ok "platform" "${SPARK_OS}/${SPARK_ARCH} · ${ACCEL} · backend ${BACKEND}"
  dashboard_row ok "memory budget" "${TOTAL_MEM_GB} GB total · ${OS_RESERVE_GB} reserved · ${BUDGET_GB} usable"
  return 0
}

print_setup_overview() {
  local verbose="${1:-1}" summary state="partial"
  summary=$(setup_status_summary)
  [[ "$summary" == */* && "$summary" != *"missing:"* ]] && state="ok"
  printf "\n  ${BOLD}Setup${NC}\n"
  dashboard_row "$state" "prerequisites" "$summary"
  [[ "$verbose" != "1" && "$state" == "ok" ]] && return 0
  if [[ "$BACKEND" == "vllm" ]]; then
    if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
      dashboard_row ok "GPU" "$(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader 2>/dev/null | head -1 || echo detected)"
    else
      dashboard_row missing "GPU" "not detected"
    fi
    if [[ -n "$(detect_ngc_image)" ]]; then dashboard_row ok "vLLM image" "$(detect_ngc_image)"; else dashboard_row missing "vLLM image" "run spark setup"; fi
  else
    if command -v ollama >/dev/null 2>&1; then dashboard_row ok "Ollama" "$(ollama --version 2>/dev/null | head -1 || echo installed)"; else dashboard_row missing "Ollama" "run spark setup"; fi
    if ollama_reachable; then dashboard_row ok "Ollama API" "http://localhost:11434"; else dashboard_row missing "Ollama API" "not reachable"; fi
  fi
  return 0
}

print_services_overview() {
  local inference_only="${1:-0}" gw_state="stopped" gw_detail ws_count
  printf "\n  ${BOLD}Services${NC}\n"
  if gateway_api_ready; then
    gw_state="ready"; gw_detail="ready · port $(gateway_configured_port) · providers $(gateway_provider_list)"
  elif gateway_running_state; then
    gw_state="warn"; gw_detail="not ready · port $(gateway_configured_port) · providers $(gateway_provider_list)"
  else
    gw_detail="stopped · port $(gateway_configured_port) · providers $(gateway_provider_list)"
  fi
  dashboard_row "$gw_state" "LiteLLM gateway" "$gw_detail"
  if docker_running; then dashboard_row ok "Docker" "running"; else dashboard_row missing "Docker" "not running"; fi
  if metrics_installed; then
    if metrics_active && metrics_healthy; then dashboard_row ok "Metrics endpoint" "healthy · $(metrics_target)${METRICS_SERVE_PATH}/metrics"; else dashboard_row warn "Metrics endpoint" "not healthy · spark metrics start"; fi
  fi
  [[ "$inference_only" == "1" ]] && return 0
  if workspace_configured; then
    ws_count=$(workspace_service_count)
    if [[ "$ws_count" -gt 0 ]]; then dashboard_row running "Workspace compose" "${ws_count} service(s) running"; else dashboard_row stopped "Workspace compose" "configured, no running services"; fi
  else
    dashboard_row missing "Workspace compose" "not configured"
  fi
  if command -v tailscale >/dev/null 2>&1 && tailscale status >/dev/null 2>&1; then
    dashboard_row ok "Tailscale" "connected"
  elif command -v tailscale >/dev/null 2>&1; then
    dashboard_row warn "Tailscale" "installed, not connected"
  else
    dashboard_row missing "Tailscale" "not installed"
  fi
  return 0
}

print_vllm_model_table() {
  local models=() needs=() wts=() kvs=() ports=() ups=() cnames=() instances=() routes=()
  local reserved=0 name model port need wt kv instance route
  while IFS=$'\t' read -r name model port need wt kv instance route; do
    [[ -z "$name" ]] && continue
    model="${model:-unknown}"
    models+=("$model"); needs+=("${need:-?}"); wts+=("${wt:-?}"); kvs+=("${kv:-?}")
    ports+=("${port:-?}"); ups+=("$(container_uptime "$name")"); cnames+=("$name")
    instances+=("${instance:-$name}"); routes+=("${route:-$model}")
    [[ "${need:-}" =~ ^[0-9]+([.][0-9]+)?$ ]] && reserved=$(awk -v a="$reserved" -v b="$need" 'BEGIN{printf "%.1f", a+b}')
  done < <(list_managed_containers)

  if [[ ${#models[@]} -eq 0 ]]; then
    dashboard_row missing "models" "none being served"
    return 0
  fi

  local i now pk state state_color route_state
  for i in "${!models[@]}"; do
    local api prefix
    api=$(model_api_kind "${cnames[$i]}"); prefix=vllm
    [[ "$api" != systemone ]] || prefix=systemone
    state=$(status_model_runtime_state "${cnames[$i]}" "${ports[$i]}" || true)
    case "$state" in ready) state_color="$GREEN" ;; starting) state_color="$YELLOW" ;; *) state_color="$RED" ;; esac
    printf "  ${state_color}●${NC} ${BOLD}%s${NC}  %s%s%s\n" "${instances[$i]}" "$state_color" "$state" "$NC"
    printf "    Model:   %s · %s\n" "${models[$i]}" "$(container_config_descriptor "${cnames[$i]}")"
    printf "    Direct:  http://localhost:%s%s · up %s\n" "${ports[$i]}" "$(model_api_path "$api")" "${ups[$i]}"
    if gateway_model_routed vllm "${routes[$i]}"; then route_state="routed"; else route_state="not routed"; fi
    printf "    Gateway: http://localhost:%s%s · model %s/%s · %s\n" \
      "$(gateway_configured_port)" "$(model_api_path "$api")" "$prefix" "${routes[$i]}" "$route_state"
    printf "    Memory:  %s GB weights · %s GB KV cache · %s GB reserved\n" \
      "${wts[$i]}" "${kvs[$i]}" "${needs[$i]}"
    now=$(container_current_gb "${cnames[$i]}"); pk=$(container_peak_gb "${cnames[$i]}")
    if [[ -n "$now" || -n "$pk" ]]; then
      printf "    Live:    %s GB now · %s GB peak\n" "${now:-—}" "${pk:-—}"
    fi
  done
  local free
  free=$(awk -v b="$BUDGET_GB" -v r="$reserved" 'BEGIN{printf "%.1f", b-r}')
  printf "  ${DIM}Capacity: %s GB total · %s GB OS · %s GB allocated · %s GB allocatable${NC}\n" \
    "$TOTAL_MEM_GB" "$OS_RESERVE_GB" "$reserved" "$free"

  local host_line
  host_line=$(free -g 2>/dev/null | awk '
    /^Mem:/  { m=sprintf("RAM %d/%d GB used · %d avail", $3, $2, $7) }
    /^Swap:/ { if ($2+0>0) s=sprintf("swap %d/%d GB", $3, $2) }
    END      { if (m!="") printf "%s%s", m, (s!="" ? " · " s : "") }')
  [[ -n "$host_line" ]] && printf "  ${DIM}Live:        %s${NC}\n" "$host_line"
  return 0
}

print_ollama_model_table() {
  if ! command -v ollama >/dev/null 2>&1; then
    dashboard_row missing "Ollama models" "Ollama not installed"
    return 0
  fi
  local model loaded=() state state_color route_state
  while IFS= read -r model; do
    [[ -n "$model" ]] && loaded+=("$model")
  done < <(ollama ps 2>/dev/null | awk 'NR>1{print $1}' || true)
  if [[ ${#loaded[@]} -eq 0 ]]; then
    dashboard_row missing "models" "none being served"
    return 0
  fi
  if ollama_reachable; then state=ready; state_color="$GREEN"; else state=unhealthy; state_color="$RED"; fi
  for model in "${loaded[@]}"; do
    printf "  ${state_color}●${NC} ${BOLD}%s${NC}  %s%s%s\n" "$model" "$state_color" "$state" "$NC"
    printf "    Direct:  http://localhost:11434/api\n"
    if gateway_model_routed ollama "$model"; then route_state="routed"; else route_state="not routed"; fi
    printf "    Gateway: http://localhost:%s/v1 · model ollama_chat/%s · %s\n" \
      "$(gateway_configured_port)" "$model" "$route_state"
  done
  return 0
}

print_models_overview() {
  local title="${1:-Models}"
  printf "\n  ${BOLD}%s${NC}\n" "$title"
  if [[ "$BACKEND" == "ollama" ]]; then
    print_ollama_model_table
  else
    print_vllm_model_table
  fi
  return 0
}

print_workspace_overview() {
  local task_url="" n8n_url="" hermes_url="" mode="" model="" task_manager=""
  printf "\n  ${BOLD}Agent workspace${NC}\n"
  if ! workspace_configured; then
    dashboard_row missing "workspace" "not configured"
    return 0
  fi
  task_manager=$(workspace_task_manager)
  task_url=$(workspace_task_manager_url)
  n8n_url=$(workspace_read_env N8N_URL 2>/dev/null || true)
  hermes_url=$(workspace_read_env HERMES_URL 2>/dev/null || true)
  mode=$(workspace_read_env WORKSPACE_TAILSCALE_MODE 2>/dev/null || true)
  model=$(workspace_main_model 2>/dev/null || true)
  dashboard_row ok "workspace" "configured (${mode:-unknown} mode)"
  dashboard_row ok "Hermes model" "${model:-unset}"
  dashboard_row ok "$(workspace_task_manager_label "$task_manager")" "${task_url:-unset}"
  dashboard_row ok "n8n" "${n8n_url:-unset}"
  dashboard_row ok "Hermes" "${hermes_url:-unset}"
  return 0
}
