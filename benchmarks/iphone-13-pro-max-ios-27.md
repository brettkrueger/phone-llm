# iPhone 13 Pro Max, iOS 27

| | |
|---|---|
| Phone | iPhone 13 Pro Max, 6 GB of memory |
| iOS | 27.2.1 |
| llama.cpp | b13034 |
| Settings | 8192-token context, one request at a time, thinking off, over USB |
| Measured | December 2026 |

The models are in the order the app tries them: best average score first.

| Model | Download | Math | Instructions | Reads, tokens/s | Writes, short prompt | Writes, long prompt |
|---|---|---|---|---|---|---|
| [Qwen3.5 4B](https://huggingface.co/unsloth/Qwen3.5-4B-GGUF) | 2.7 GB | 92% | 85% | 121 | 8.4 | 8.3 |
| [Granite 4.1 3B](https://huggingface.co/unsloth/granite-4.1-3b-GGUF) | 2.1 GB | 89% | 79% | 172 | 13.5 | 13.2 |
| [Gemma 4 E4B](https://huggingface.co/unsloth/gemma-4-E4B-it-qat-GGUF) | 4.2 GB | 84% | 82% | 209 | 8.5 | 8.0 |
| [MiniCPM5 2B](https://huggingface.co/openbmb/MiniCPM5-2B-GGUF) | 1.6 GB | 77% | 82% | 267 | 19.8 | 19.1 |
| [Gemma 4 E2B](https://huggingface.co/unsloth/gemma-4-E2B-it-qat-GGUF) | 2.6 GB | 73% | 75% | 776 | 20.7 | 20.3 |
| [LFM3 1.7B](https://huggingface.co/LiquidAI/LFM3-1.7B-GGUF) | 1.1 GB | 80% | 67% | 375 | 25.3 | 25.1 |
| [Qwen3.5 2B](https://huggingface.co/unsloth/Qwen3.5-2B-GGUF) | 1.3 GB | 64% | 62% | 364 | 21.0 | 20.9 |
| [Qwen3.5 0.8B](https://huggingface.co/unsloth/Qwen3.5-0.8B-GGUF) | 0.5 GB | 50% | 59% | 759 | 42.2 | 40.9 |

The files are the 4-bit ones the app downloads; [Models.swift](../PhoneLLM/Models.swift) has their exact versions.

## Speed

Each number is the average of two runs, each started once iOS reported normal heat. The long prompt is about 1,340 tokens, and the reading speed comes from it. Writing speed is in tokens/s.

The models ran one after another, so the phone was warm. Fully rested, Qwen3.5 4B reads about 139 tokens/s and writes about 10. After a long hot spell it dropped to 3.6.

## Accuracy

The margin is up to about ±10 points, so small gaps between models mean little.

The scores come from [lm-evaluation-harness](https://github.com/EleutherAI/lm-evaluation-harness), through the app's chat API, with its standard prompts and greedy decoding:

- **Math** is [GSM8K](https://huggingface.co/datasets/openai/gsm8k), grade-school word problems, with 5 examples (`flexible-extract`). The harness stops these replies at 256 tokens, which cut some answers off before the result, so replies without a final answer line were asked again with room for 1,024. That raised the scores by 0 to 11 points.
- **Instructions** is [IFEval](https://huggingface.co/datasets/google/IFEval), following instructions exactly, with no examples (prompt-level strict).

Only the first 100 questions of each test were used, so don't compare these scores directly with published ones, which use the full sets.

Qwen3.5 4B was scored on the phone. The others were scored on a Mac, with the same model files and the app's own server code.
