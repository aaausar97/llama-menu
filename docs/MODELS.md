# Model Lineup

The default model directory is `~/.models/`; `LLAMA_MODELS_DIR` can override it. Single Server runs one model; when using the [Chat + Embeddings profile](guide.md#chat--embeddings-setup), both models must fit in memory together.

## Download examples

For actual use, after building and from the checkout root, use a Hugging Face repo ID that contains a GGUF. The downloader prefers Q4_K_M when available. These commands contact Hugging Face and write to the configured model directory; they are not test commands.

```bash
./models download unsloth/Qwen3.5-9B-GGUF
./models download bartowski/gemma-4-12B-it-GGUF
./models download bartowski/google_gemma-4-26B-A4B-it-GGUF
```

## Example models

| Model | File Size | RAM Usage | Best For |
|-------|-----------|-----------|----------|
| Qwen3.5-9B-Instruct Q4_K_M | ~5–6GB | ~6.5GB | Daily driver — agentic, tool calling, coding |
| Gemma 4 12B Instruct Q4_K_M | 7.1GB | ~7.5GB | Coding, 128K context, multimodal |
| Gemma 4 26B-A4B Q4_K_M | 16GB | ~16GB | Best reasoning, MoE (4B active params) |
| Qwen3.5-0.8B Q4_K_M | 553MB | ~0.5GB | Speculative decoding draft model |

## Performance (M5 Pro 24GB)

| Model | Context | Speed | RAM |
|-------|---------|-------|-----|
| Qwen3.5-9B | 16K | ~33 tok/s | ~6.5GB |
| Gemma 4 12B | 16K | ~28 tok/s | ~7.5GB |
| Gemma 4 26B-A4B | 16K | ~12 tok/s | ~16GB |

The earlier guide also recorded ~12 tok/s for Gemma 4 26B-A4B at 8K context. These are historical measurements, not guarantees. The guide's measurements used Metal offload, automatic Flash Attention and Q8_0 KV cache.

See [server flags](guide.md#server-flags-explained) for generated launch settings and the [legacy wired-memory note](guide.md#legacy-wired-memory-tool) for the historical system tool.
