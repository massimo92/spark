# PaddleOCR-VL

Runs `PaddlePaddle/PaddleOCR-VL-1.8` at the pinned revision in `bundle.json`.
It reads documents (text, tables, formulas, charts, seals); it is not a chat
model, and Spark never selects it as the chat `main`.

`spark setup` installs it on every vLLM server as the instance `ocr`. To manage
it by hand:

```sh
spark pull paddleocr-vl
spark run paddleocr-vl --name ocr --dry-run
spark run paddleocr-vl --name ocr
spark logs ocr
spark stop ocr
```

Clients use the LiteLLM route `vllm/ocr`. That name is the contract: Spark
assigns the port, and it can change between launches.

```sh
base64 < invoice.png | tr -d '\n' | jq -Rs '{
  model: "vllm/ocr",
  temperature: 0,
  messages: [{role: "user", content: [
    {type: "image_url", image_url: {url: ("data:image/png;base64," + .)}},
    {type: "text", text: "OCR:"}
  ]}]
}' | curl -fsS http://localhost:4000/v1/chat/completions \
  -H "Authorization: Bearer $LITELLM_API_KEY" \
  -H 'Content-Type: application/json' -d @-
```

Memory: measured on a GX10 with these arguments, 1.7 GiB of weights plus a
fixed 3 GiB KV pool, 5.3 GiB of GPU memory in total. Spark reserves 10% of the
host memory for it, which is deliberately more than that. Limits: 16k tokens of
context and eight concurrent requests.

The launch does not use `--trust-remote-code`: vLLM implements the architecture
natively. `HF_HUB_OFFLINE=1` keeps the container from contacting Hugging Face,
so the pinned revision must be downloaded first (`spark pull paddleocr-vl`).

Source: [model card](https://huggingface.co/PaddlePaddle/PaddleOCR-VL-1.8).
Model weights: Apache-2.0.
