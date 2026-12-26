# Based on spark by Massimo Angelini - https://github.com/massimo92/spark

# Client metadata observed for these specific routes. The running backend wins
# for deployment limits and features that can be changed at launch.
gateway_model_client_info() {
  case "$1" in
    vllm/Saren/Qwen3.8-Flash-Next-W4A16-AutoRound-hybrid)
      printf '%s\n' '{"spark_dsh_compat":{"supportsDeveloperRole":false,"chatTemplateKwargs":{"preserve_thinking":true}}}'
      ;;
    chatgpt/gpt-6-astra|chatgpt/gpt-6.1-sol|chatgpt/gpt-6-luna)
      local context=272000
      [[ "$1" != chatgpt/gpt-6.1-sol ]] || context=500000
      printf '{"spark_context_window":%s,"max_input_tokens":%s,"supports_vision":true,"spark_reasoning_efforts":{"low":"low","medium":"medium","high":"high","xhigh":"xhigh","max":"max"},"spark_dsh_compat":{"supportsMaxOutputTokens":false}}\n' "$context" "$context"
      ;;
    *) printf '{}\n' ;;
  esac
}

gateway_vllm_template_tokens() {
  local model="$1" port="$2" effort="$3" response status
  response=$(jq -nc --arg model "$model" --arg effort "$effort" '
    {model:$model,messages:[{role:"user",content:"OK"}],add_generation_prompt:true} +
    (if $effort == "default" then {}
     elif $effort == "off" then {chat_template_kwargs:{enable_thinking:false}}
     else {chat_template_kwargs:({enable_thinking:true} +
       (if $effort == "enabled" then {} else {reasoning_effort:$effort} end))}
     end)' |
    curl --noproxy '*' -sS --connect-timeout 1 --max-time 2 -w '\n%{http_code}' \
      -H 'Content-Type: application/json' -d @- "http://127.0.0.1:$port/tokenize") || return 1
  status="${response##*$'\n'}"
  case "$status" in
    200) jq -ce '.tokens | select(type == "array" and length > 0)' <<<"${response%$'\n'*}" ;;
    400|422) printf 'null\n' ;;
    *) return 1 ;;
  esac
}

gateway_vllm_detokenize() {
  local model="$1" port="$2" tokens="$3"
  jq -nc --arg model "$model" --argjson tokens "$tokens" '{model:$model,tokens:$tokens}' |
    curl --noproxy '*' -fsS --connect-timeout 1 --max-time 2 \
      -H 'Content-Type: application/json' -d @- "http://127.0.0.1:$port/detokenize" |
    jq -er '.prompt | strings'
}

gateway_vllm_template_reasoning() {
  local model="$1" port="$2" effort tokens probe aliased texts='[]' text
  [[ "$port" =~ ^[1-9][0-9]{0,4}$ && "$port" -le 65535 ]] || return 1
  # An HTTP success is insufficient. Many templates silently ignore unknown
  # kwargs or fall back to their default when given an unknown effort.
  probe=$({
    for effort in default enabled spark-unknown-effort off minimal low medium high xhigh max; do
      tokens=$(gateway_vllm_template_tokens "$model" "$port" "$effort") || return 1
      [[ "$effort" != default && "$effort" != enabled || "$tokens" != null ]] || return 1
      jq -nc --arg effort "$effort" --argjson tokens "$tokens" '{key:$effort,value:$tokens}'
    done
  } | jq -sce 'select(length == 10) | from_entries') || return 1
  # Templates may normalize synonyms (minimal->low, high/max->xhigh). Such a
  # group is kept only when its rendered prompt names exactly one member.
  aliased=$(jq -c '
    [to_entries[] | select(.key | IN("minimal","low","medium","high","xhigh","max")) |
      select(.value != null)] | group_by(.value) | map(select(length > 1) | .[0].value) | .[]' <<<"$probe")
  while IFS= read -r tokens; do
    [[ -n "$tokens" ]] || continue
    text=$(gateway_vllm_detokenize "$model" "$port" "$tokens" 2>/dev/null) || continue
    texts=$(jq -c --argjson tokens "$tokens" --arg text "$text" '. + [{tokens:$tokens,text:$text}]' <<<"$texts")
  done <<<"$aliased"
  jq -nce --argjson probe "$probe" --argjson texts "$texts" '
    [$probe | to_entries[] | select(.key | IN("minimal","low","medium","high","xhigh","max")) |
      select(.value != null)] as $positive |
    # A lone level that renders like an unknown effort is the template default.
    ($positive | group_by(.value) | map(
      if length == 1 then first
      else . as $group | ([$texts[] | select(.tokens == $group[0].value) | .text] | first) as $text |
        [$group[] | .key as $level |
          select($text != null and ($text | test("(^|[^A-Za-z0-9_-])" + $level + "($|[^A-Za-z0-9_-])")))] |
        if length == 1 then first else empty end
      end)) as $distinct |
    (if $probe.off != null and $probe.off != $probe.enabled and
        all($positive[]; .value != $probe.off) then [{key:"off",value:$probe.off}] else [] end
    ) as $off |
    ($distinct + $off) as $efforts |
    select(($distinct | length) > 0 and ($efforts | length) > 1) |
    [$efforts[] | select(.value == $probe.default) | .key] as $defaults |
    {spark_reasoning_efforts:($efforts | map({key,value:(if .key == "off" then null else .key end)}) | from_entries),
     spark_dsh_compat:{supportsDeveloperRole:false,thinkingFormat:"chat-template",
       chatTemplateKwargs:{enable_thinking:{"$var":"thinking.enabled"},
         reasoning_effort:{"$var":"thinking.effort",omitWhenOff:true}}}} +
    (if ($defaults | length) == 1 then {spark_default_reasoning_effort:$defaults[0]} else {} end)
  ' 2>/dev/null
}

# The model name vLLM answers to. A launch can rename it with
# --served-model-name (its first value is the reported name); requests that
# use the Hugging Face id then fail with 404.
gateway_vllm_served_name() {
  local container="$1" model="$2" served
  served=$(docker inspect --format '{{json .Config}}' "$container" 2>/dev/null | jq -r '
    ((.Entrypoint // []) + (.Cmd // [])) as $args |
    [range(0; $args | length) as $i |
      if $args[$i] == "--served-model-name" then $args[$i+1]
      elif ($args[$i] | startswith("--served-model-name=")) then $args[$i] | sub("^--served-model-name="; "")
      else empty end] | map(select(type == "string")) | last // empty' 2>/dev/null || true)
  # The name is written into LiteLLM YAML; refuse anything that could break it.
  [[ "$served" =~ ^[A-Za-z0-9][A-Za-z0-9._/:-]*$ ]] || served="$model"
  printf '%s\n' "$served"
}

gateway_vllm_model_info() {
  local container="$1" model="$2" port="${3:-}" served="${4:-$2}" runtime profile known artifact detected='{}'
  runtime=$(docker inspect --format '{{json .Config}}' "$container" 2>/dev/null || true)
  known=$(gateway_model_client_info "vllm/$model") || return 1
  if [[ -n "$port" ]] && jq -e 'any(.Cmd[]?; . == "--reasoning-parser" or startswith("--reasoning-parser="))' \
    <<<"$runtime" >/dev/null 2>&1; then
    detected=$(gateway_vllm_template_reasoning "$served" "$port" 2>/dev/null) || detected='{}'
  fi
  artifact=$(jq -r '.Labels["spark.bundle.artifact"] // empty' <<<"$runtime" 2>/dev/null || true)
  [[ "$artifact" =~ ^[a-zA-Z0-9._-]+$ ]] || artifact=""
  profile=$(BUNDLE_ARTIFACT_KEY="$artifact" profile_file_for "$model")
  profile=$(jq -ce 'select(type == "object")' "$profile" 2>/dev/null || printf '{}')
  printf '%s\n' "$runtime" | jq -c --argjson profile "$profile" --argjson known "$known" --argjson detected "$detected" '
    def value($flag):
      . as $args | [range(0; length) as $i |
        if $args[$i] == $flag then $args[$i+1]
        elif $args[$i] | startswith($flag + "=") then $args[$i] | split("=")[1:] | join("=")
        else empty end] | last;
    def positive: tonumber? | select(. > 0 and . == floor);
    def runtime_length:
      if type == "string" and test("^[0-9]+([.][0-9]+)?[kKmM]$") then
        (.[:-1] | tonumber) *
          (if endswith("k") then 1000 elif endswith("K") then 1024
           elif endswith("m") then 1000000 else 1048576 end) | floor
      else positive end;
    (.Cmd // []) as $args |
    ([($args | value("--max-model-len") | runtime_length),
      (.Labels["spark.max_model_len"] | positive)] | first) as $context |
    ($args | value("--limit-mm-per-prompt") | fromjson? // {}) as $media |
    ($args | value("--reasoning-parser")) as $parser |
    ($args | value("--reasoning-effort-map") | fromjson? // {}) as $efforts |
    ($args | value("--override-generation-config") | fromjson? // {}) as $generation |
    ([$generation.max_new_tokens,
      (if ($args | value("--generation-config")) as $source | $source == null or $source == "auto"
       then $profile.hf.raw.generation_config.max_new_tokens else null end)] | map(positive) | first) as $output |
    (if $context != null and $output != null then [$context, $output] | min else $output end) as $output_limit |
    {mode:"chat",
     spark_context_window:$context,
     max_input_tokens:$context,
     max_output_tokens:$output_limit,
     spark_max_output_tokens:$output_limit,
     supports_vision:(if $media.image == 0 or (($media.image | objects | .count) // -1) == 0 then false
       elif .Labels["spark.is_multimodal"] == "true" then true
       elif .Labels["spark.is_multimodal"] == "false" then false
       else ($profile.is_multimodal | if . == "true" then true
         elif . == "false" then false else . end) end),
     supports_function_calling:(($args | index("--enable-auto-tool-choice")) != null and
       ($args | value("--tool-call-parser")) != null)}
    + (if ($efforts | type) == "object" and $parser != null and ($detected | length) == 0
       then ($efforts | keys | map(select(test("^(minimal|low|medium|high|xhigh|max)$"))) |
         map({key:.,value:.}) | from_entries |
         if length > 0 then {spark_reasoning_efforts:.} else {} end)
       else {} end)
    + (if ($detected | length) > 0 then $known * $detected else {} end)
    # Clients can call the OCR route, but chat model pickers must skip it.
    + (if .Labels["spark.api"] == "ocr" then {spark_api:"ocr"} else {} end)
    | with_entries(select(.value != null))
  ' 2>/dev/null | awk 'NF { print; found=1 } END { if (!found) print "{\"mode\":\"chat\"}" }'
}

gateway_ollama_model_info() {
  local model="$1" runtime details
  runtime=$(curl -fsS --max-time 2 http://127.0.0.1:11434/api/ps 2>/dev/null || printf '{}')
  details=$(jq -nc --arg model "$model" '{model:$model}' |
    curl -fsS --max-time 2 -H 'Content-Type: application/json' -d @- \
      http://127.0.0.1:11434/api/show 2>/dev/null || printf '{}')
  jq -nc --arg model "$model" --arg runtime "$runtime" --arg details "$details" '
    (($runtime | fromjson? | objects) // {}) as $runtime |
    (($details | fromjson? | objects) // {}) as $details |
    ($runtime.models // [] | map(select(.name == $model or .name == ($model + ":latest"))) |
      first | .context_length | select(type == "number" and . > 0)) as $context |
    {mode:"chat",spark_context_window:$context,max_input_tokens:$context}
    + (if $details.capabilities | type == "array" then
        {supports_vision:($details.capabilities | index("vision") != null),
         supports_function_calling:($details.capabilities | index("tools") != null)}
       else {} end)
  ' | awk 'NF { print; found=1 } END { if (!found) print "{\"mode\":\"chat\"}" }'
}
