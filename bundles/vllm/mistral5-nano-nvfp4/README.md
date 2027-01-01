# Mistral 5 Nano on GB10

Runs Mistral's official `mistralai/NemoChonk-Nano-95B-A7B-Preview` weights
(95B parameters, 7B active) at the revision pinned in `bundle.json`, with tools,
images and reasoning enabled.

```sh
spark pull mistral5-nano-nvfp4
spark run mistral5-nano-nvfp4 --dry-run
spark run mistral5-nano-nvfp4          # publish it in LiteLLM, main does not change
spark run mistral5-nano-nvfp4 --main   # publish it and make it main
```

The weights are a 63 GB download. The LiteLLM route is
`vllm/mistralai/NemoChonk-Nano-95B-A7B-Preview`.

## What gets installed

- Base image: the official `vllm/vllm-openai` nightly for commit `c314ea5e6cf0`,
  pinned by digest. No released vLLM supports Mistral 5 yet (0.36.0 does not).
- One Python-only patch, checked by SHA-256 before it is applied. The published
  weights store the routed experts in MXFP4 (4-bit) but the output layer and the
  GDP projections in BF16. The patch lets vLLM's own `--quantization-config`
  quantize those to NVFP4 while loading, and lets the target and the MTP drafter
  use the quantized output layer.
- `initialize.py` checks the SHA-256 of the weights and tokenizer, links them into
  the bundle's directory, and writes the small `config.json` that Spark needs.
  The weights are not copied or converted on disk.

The server runs offline and without telemetry. Images must be sent as data URLs:
image links are rejected (`--allowed-media-domains none.invalid`).

## Why this mix

Measured on a GX10 with driver 580.142, one user, temperature 0. Loss is the mean
negative log-likelihood of 27 fixed English, Spanish and Python texts (42,063
tokens): lower is better, and two runs differ by less than 0.001. Every variant
solved the same 26 short tasks (reasoning, tools, JSON, images, long prompt).
These are small samples: they can miss differences in quality between variants.

| Quantized to NVFP4 while loading | Decode tok/s | Weights GiB | Loss |
|---|---:|---:|---:|
| Nothing (as published) | 30 | 58.4 | 0.3685 |
| **Output layer + GDP (this bundle)** | **54** | **54.8** | **0.3760** |
| Output layer + GDP + shared and routed-expert projections | 59 | 54.2 | 0.3937 |
| Same as above, 3 MTP tokens instead of 1 | 50 | 54.2 | 0.3943 |

With low reasoning effort, Qwen4 decoded at 51 tok/s on the same machine.
Prefill is about 2,900 tok/s. A repeated 12,000-token prompt starts in 0.3 s.

## Reasoning effort

Mistral 5 is a reasoning model and reasoning cannot be turned off. Requests with `none` or `minimal` run as `low`,
`medium` as `high`, and `xhigh` as `max`. Clients should send `reasoning_effort`;
`chat_template_kwargs` is rejected by the Mistral tokenizer.

## Sampling and known quirks

Requests that set no sampling run at temperature 0.7 with `min_p` 0.005. Mistral
recommends temperature 1.0 with that `min_p`, but at 1.0 long Spanish answers had
more stray foreign words (7 in 13,600 words against 2 in 13,800 at 0.7).

This is a preview model. The published weights and this bundle both show those
stray words, and both sometimes reason for thousands of tokens at `low` effort when
asked for an exact number of words (8 and 10 of 32 answers hit a 3,000-token limit).

## Limits

- Prefill is about half as fast as Qwen4 on the same machine, so long new prompts
  take longer to start.
- Quantizing the output layer and GDP loses a little quality: loss goes from 0.3685
  to 0.3760.
- 128k context, 8 concurrent requests and a fixed 2 GiB KV cache (about 321,000
  tokens shared by all requests, so not eight full contexts).
- NVIDIA recommends driver 595 or newer for some CUDA 13.2 kernels. This bundle
  avoids them on 580 with the Humming backend and `TORCH_SDPA` for images.
- It does not fit beside another large model on a 121 GB machine.

## License

The weights use the
[Mistral 5 Ecosystem Open-Weight License](https://huggingface.co/mistralai/NemoChonk-Nano-95B-A7B-Preview/blob/001e8a39c5a0559a4da5683056bcc5547f0a2a18/LICENSE.md),
a modified MIT license. You need a separate commercial license from Mistral if you
or your affiliates run a Model-as-a-Service business, or if your combined revenue
is above 1 billion US dollars in any 12 months. Read the license before you give
third parties access to the model.

vLLM, which the patch modifies, is Apache-2.0. Spark's own files are MIT.
