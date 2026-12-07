---
name: laptop-llm
description: >-
  Use this skill when offloading routine log parsing, text summarization, context compression,
  or initial code/test drafting to the remote Ubuntu laptop server running Ollama
  (qwen3.5:4b and qwen3.5:9b) or uncensored Qwen4-35B-A3B via llama.cpp over Tailscale SSH.
---

# Laptop LLM Bridge

Offload heavy or repetitive text/code tasks to the remote Ubuntu laptop via
[laptop_llm.py](../../../scripts/laptop_llm.py) so the main workstation stays silent and only
compressed results enter the main context.

## Configuration

Set `LAPTOP_LLM_HOSTS` to your Tailscale and optional LAN fallback targets:

```bash
export LAPTOP_LLM_HOSTS="user@100.x.y.z,user@192.168.1.100"
```

## Model Selection

- **`--fast` (`qwen3.5:4b`, default):** Log parsing, JSON extraction, summarizing long
  outputs/files, and quick drafts.
- **`--code` (`qwen3.5:9b`):** Initial code drafts, refactoring suggestions, unit tests, and
  structured schemas.
- **`--uncensored` / `--qwen4` (`Qwen4-35B-A3B-abliterated-UD-IQ2_XS`):** Uncensored 35B MoE
  (3B active) via `llama-server` with `mmap` + `lazy-mode on` reading the 10.7 GiB n-gram
  table from NVMe SSD.
- **Auto-unload:** CLI single-shot modes unload immediately (`keep_alive=0`), while `--chat-json`
  keeps the active model warm for 2 minutes (`keep_alive_s=120`) and enforces mutual exclusion.

## Usage

```bash
cat server.log | ./scripts/laptop_llm.py --fast "Выдели корневую причину ошибки в 3 пунктах"
./scripts/laptop_llm.py --code "Напиши pytest-тест для эндпоинта /health"
./scripts/laptop_llm.py --uncensored "Твой запрос"
./scripts/laptop_llm.py --status
```
