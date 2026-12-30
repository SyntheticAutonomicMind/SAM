<!-- SPDX-License-Identifier: CC-BY-NC-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# SAM Performance

Performance characteristics, resource expectations, and optimization guidance.

---

## Overview

SAM is a native macOS app, so its performance profile depends heavily on how you use it.

The biggest variables are:
- whether you use cloud models or a local model server
- model size
- document usage
- web/tool activity
- hardware class, especially Apple Silicon vs Intel

---

## Resource Usage

### Memory usage

Typical RAM usage varies a lot by configuration.

| Configuration | Typical RAM Usage |
|--------------|------------------|
| Cloud providers only | 150MB-300MB |
| Cloud + documents and memory-heavy workflows | 200MB-500MB |

SAM does not host a model, so its own memory use does not grow with model size.
A local model server (llama-server, Ollama, LM Studio) keeps the weights - that
process needs the RAM, not SAM.

### Disk usage

| Component | Typical Size |
|-----------|--------------|
| SAM app bundle | modest compared to model storage |
| Conversations and metadata | grows with usage |
| Per-conversation memory/vector data | depends on document and chat volume |
A local model server stores its own model files - that is the server's cache
directory, not SAM's.

### Network usage

- Local model server: only the HTTP traffic to that server
- Cloud providers: depends on prompt and response volume
- Web research: depends on searches and fetches you request
- Update checks: small and periodic

---

## Hardware Guidance

### Apple Silicon

Apple Silicon gives the best responsive experience and is what a local model
server (llama-server, Ollama, LM Studio) wants too.

### Intel Macs

SAM itself runs on Intel Macs for cloud providers and every other feature
(web search, document tools, file tools, voice). A local model server is the
user's own process and runs as well as it does on that machine.

---

## Local Model Server Expectations

Local model speed depends on:
- model size and quantization
- the server machine's RAM / unified memory
- current system load
- the server you run (llama.cpp, Ollama, LM Studio)

### General guidance

- smaller models are faster and lighter
- larger models may improve quality but increase latency and memory usage
- among llama.cpp servers, the Metal-accelerated build is usually fastest on Apple Silicon
- SAM reads the server's context size from its `/models` and budgets against it

---

## Performance Monitoring

SAM includes built-in visibility into performance-related state, including things like:
- memory usage
- context usage
- latency
- cost tracking per conversation

This helps you understand whether a slowdown is coming from the model, the prompt size, the document workload, or the surrounding system.

---

## Performance Tips

### For cloud usage

- keep conversations focused when possible
- start a fresh conversation for a completely different subject
- choose lighter models for simple work

### For a local model server

- use smaller models when speed matters more than raw capability
- give the server process the RAM it needs
- use quantized models (Q4_K_M, Q5_K_M) for a better memory/speed tradeoff
- check the server's context size - SAM budgets the prompt against it

### For document workflows

- import only what you need for the current task when possible
- very large documents increase indexing and retrieval work
- structured text is generally easier to process than poor-quality scanned content

### For voice workflows

- use a fast model for responsive interaction
- enable streaming TTS for natural conversation flow
- select appropriate audio devices to avoid resampling overhead

---

## Context Size and Responsiveness

Longer context windows can improve continuity, but they also increase work for the model.

SAM manages this by:
- trimming older context
- recalling archived context when useful
- avoiding unbounded prompt growth
- using userContext for dynamic content (KV cache stability)

That balance is important for keeping long-lived conversations usable.

---

## Practical Recommendations

If you want the best overall experience:
- use Apple Silicon
- use a local model server for privacy-sensitive tasks
- use cloud models when you want broader hosted capability
- let SAM's memory and retrieval features do the heavy lifting instead of pasting huge context blocks manually

---

## See Also

- [Providers](PROVIDERS.md)
- [Memory](MEMORY.md)
- [Architecture](ARCHITECTURE.md)
- [Installation](INSTALLATION.md)
