#!/usr/bin/env bash
# Based on spark by Massimo Angelini - https://github.com/massimo92/spark
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
export HOME="$fixture"
export SPARK_BACKEND=vllm SPARK_ACCEL=cuda-unified
# shellcheck disable=SC1091
source "$ROOT_DIR/spark"

FIXTURE_MODEL='Saren/Qwen3.8-Flash-Next-W4A16-AutoRound-hybrid'
gateway_load_config() {
  jq -nc --arg model "$FIXTURE_MODEL" '{main:{model:$model,provider:"vllm"},providers:{vllm:{enabled:true}}}'
}
list_managed_containers() { printf 'fixture\t%s\t8012\n' "$FIXTURE_MODEL"; }
model_api_kind() { printf 'chat\n'; }
gateway_vllm_template_tokens() {
  [[ "$2" == 8012 ]] || return 1
  if [[ "${ignore_effort:-0}" == 1 ]]; then printf '[5]\n'; return; fi
  if [[ "${aliased_effort:-0}" == 1 ]]; then
    # Normalizing template: minimal=low, high/max=xhigh, unknown=medium.
    case "$3" in
      off) printf '[1]\n' ;;
      minimal|low) printf '[2]\n' ;;
      high|xhigh|max) printf '[4]\n' ;;
      *) printf '[3]\n' ;;
    esac
    return
  fi
  case "$3" in
    off) printf '[1]\n' ;;
    low) printf '[2]\n' ;;
    medium) printf '[3]\n' ;;
    default|enabled|xhigh) printf '[4]\n' ;;
    *) printf 'null\n' ;;
  esac
}
docker() {
  jq -nc --arg length "$length" '
    {Cmd:["--max-model-len="+$length,"--reasoning-parser","qwen3","--enable-auto-tool-choice",
      "--tool-call-parser","qwen3_coder","--limit-mm-per-prompt","{\"image\":0}",
      "--override-generation-config","{\"max_new_tokens\":1024}"],
     Labels:{"spark.max_model_len":"4096","spark.is_multimodal":"true"}}'
}
length=32K
yaml=$(gateway_generate_litellm_yaml)
primary=$(printf '%s\n' "$yaml" | sed -n 's/^    model_info: //p' | jq -cs 'select(length == 2 and .[0] == .[1]) | .[0]')
jq -e '.spark_context_window == 32768 and .max_input_tokens == 32768 and .max_output_tokens == 1024
  and .spark_max_output_tokens == 1024
  and .supports_vision == false and .supports_function_calling == true
  and .spark_reasoning_efforts == {off:null,low:"low",medium:"medium",xhigh:"xhigh"}
  and .spark_default_reasoning_effort == "xhigh"' <<<"$primary" >/dev/null
gateway_vllm_detokenize() {
  case "$3" in
    '[2]') printf 'Reasoning effort is set to low.\n' ;;
    '[4]') printf '%s\n' "${xhigh_text:-Reasoning effort is set to xhigh.}" ;;
    *) printf 'no effort named here\n' ;;
  esac
}
ignore_effort=1
if gateway_vllm_template_reasoning "$FIXTURE_MODEL" 8012; then exit 1; fi
ignore_effort=0
aliased_effort=1
gateway_vllm_template_reasoning "$FIXTURE_MODEL" 8012 | jq -e '
  .spark_reasoning_efforts == {low:"low",medium:"medium",xhigh:"xhigh",off:null} and
  .spark_default_reasoning_effort == "medium"' >/dev/null
xhigh_text='high or max'
gateway_vllm_template_reasoning "$FIXTURE_MODEL" 8012 |
  jq -e '.spark_reasoning_efforts == {low:"low",medium:"medium",off:null}' >/dev/null
unset xhigh_text
aliased_effort=0
printf 'ok - gateway publishes the effective runtime limits and capabilities for vLLM and main\n'

# The OCR runs next to the chat model: LiteLLM marks its route so clients can skip it.
ocr_yaml=$(
  list_managed_containers() {
    printf 'ocr\tPaddlePaddle/PaddleOCR-VL-1.8\t8000\t1\t1\t0\tocr\tocr\n'
    printf 'chat\tOrg/Chat\t8001\t1\t1\t0\tchat\tOrg/Chat\n'
  }
  docker() {
    local api=chat
    [[ "${*: -1}" != ocr ]] || api=ocr
    jq -nc --arg api "$api" '{Cmd:["--max-model-len","16384"],Labels:{"spark.api":$api,"spark.is_multimodal":"true"}}'
  }
  gateway_load_config() { printf '%s\n' '{"providers":{"vllm":{"enabled":true}}}'; }
  gateway_generate_litellm_yaml
)
ocr_info=$(awk '/- model_name:/ {name=$3} /model_info:/ {sub(/^ *model_info: /,""); print "{\"model_name\":" name ",\"model_info\":" $0 "}"}' <<<"$ocr_yaml" |
  jq -sc '{data:.}')
jq -e '[.data[] | {key:.model_name,value:.model_info.spark_api}] | from_entries == {"vllm/ocr":"ocr","vllm/Org/Chat":null}' \
  <<<"$ocr_info" >/dev/null
printf 'ok - LiteLLM marks the OCR route so chat clients can skip it\n'
