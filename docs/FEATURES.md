<!-- SPDX-License-Identifier: CC-BY-NC-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# SAM Features

**Complete feature reference for SAM (Synthetic Autonomic Mind)**

---

## Overview

SAM is a native macOS AI assistant with a comprehensive set of features for conversation, research, document management, file operations, image and audio generation, math, and voice control. This document covers every feature in detail.

---

## Conversations

### Unlimited Conversations

Create as many conversations as you want. Each one is saved automatically to `~/Library/Application Support/SAM/conversations/` and persists across app restarts.

### Automatic Saving

Every message is saved as it's sent. You never need to manually save. If SAM crashes or you force-quit, your conversations are preserved.

### Conversation Export

Export any conversation in two formats:
- **JSON** - Full structured export with metadata, timestamps, and tool calls
- **Markdown** - Human-readable format suitable for sharing or archiving

### Conversation Import

Import previously exported conversations back into SAM.

### Context Isolation

Conversations are isolated by default. The AI in one conversation has no knowledge of other conversations. This is a privacy feature - you can have a work conversation and a personal conversation without cross-contamination.

To share context between conversations, use [Shared Topics](#shared-topics).

### Model Switching

Switch AI models at any point during a conversation. The full conversation history carries forward to the new model. Useful for starting with a fast model and switching to a more capable one for complex tasks.

### Per-Conversation Settings

Each conversation stores its own UI state:
- Panel visibility (tool cards, performance, etc.)
- Scroll position
- Active model
- Custom instructions visibility
- Tool card panel state
- Performance panel state

---

## AI Provider Support

### Cloud Providers

**OpenAI**
- Models: Frontier models with strong reasoning and coding
- Streaming support with real-time token delivery
- Function calling and tool use

**GitHub Copilot**
- Models: Multiple model families (varies by subscription)
- Device flow authentication (no manual API key needed)
- Automatic token refresh

**DeepSeek**
- Models: General and coding-optimized variants
- Cost-effective alternative for coding and general tasks

**Google Gemini**
- Models: Multimodal models with large context (up to 1M tokens)
- Strong multimodal capabilities

**MiniMax**
- Models: Large-context models optimized for efficiency
- Competitive pricing with good tool use

**OpenRouter**
- Access models from multiple providers through a single API
- Automatic model routing and load balancing

**Ollama Cloud**
- Cloud-hosted Ollama models without managing your own server
- Pay-per-token pricing

**Z.AI (Chat)**
- GLM models optimized for general conversation and reasoning
- Strong bilingual capabilities (Chinese/English)

**Z.AI (Coding)**
- GLM models optimized for coding tasks
- Supports chain-of-thought reasoning for complex coding tasks

> **Note on Claude models:** SAM does not include a direct Anthropic provider. Claude-family models are available through OpenRouter.

### Local Models

**MLX (Apple Silicon)**
- Runs models using Apple's MLX framework
- Metal GPU acceleration for fast inference
- Efficient memory usage with unified memory architecture
- Support for Hugging Face model format
- Model caching and lazy loading
- LRU eviction for memory management

**llama.cpp (Apple Silicon)**
- Runs GGUF-format models on Apple Silicon
- Compiled as a native framework (included as git submodule)
- CPU and GPU inference modes

**llama.cpp (Apple Silicon)**
- High-performance llama.cpp fork with Metal optimizations
- Runs GGUF models with improved Apple Silicon performance
- Includes llama.cpp-specific sampler chain (top-K, min-P, temperature, etc.)
- Requires Apple Silicon Mac

**Remote llama.cpp**
- Connect to a remote llama.cpp server (e.g., running on a GPU server)
- Offload inference to dedicated hardware
- Run larger models than your local machine can handle

### Model Download Manager

- Browse available models from Hugging Face
- Download progress tracking with pause/resume
- Model size estimates before download
- Automatic storage management

### Custom Endpoints

Connect to any OpenAI-compatible API:
- Local servers (Ollama, LM Studio, text-generation-webui)
- Self-hosted inference servers
- Custom routing proxies

---

## Autonomous Tool System

SAM has 14 consolidated tools (12 standard plus 2 conditional ALICE image/audio generation) that the AI uses autonomously to accomplish tasks. Each consolidated tool contains multiple operations (80+ total operations).

### File Operations

| Operation | What It Does |
|-----------|-------------|
| `read_file` | Read file content with optional line range |
| `list_dir` | List directory contents (recursive or flat) |
| `get_errors` | Check a file for compilation/lint errors |
| `get_file_info` | Get file metadata (size, type, modified time) |
| `read_tool_result` | Read large results in chunks |
| `file_search` | Find files matching a glob pattern |
| `grep_search` | Search file contents with text or regex |
| `semantic_search` | Find files by meaning using NLP |
| `list_usages` | Find all references to a symbol |
| `create_file` | Create a new file with content |
| `write_file` | Write content to a file (overwrites) |
| `append_file` | Append content to a file |
| `replace_string` | Find and replace text in a file |
| `multi_replace_string` | Batch replacements across files |
| `insert_at_line` | Insert content at a specific line |
| `rename_file` | Rename or move a file |
| `delete_file` | Delete a file or directory |
| `create_directory` | Create a directory (with parents) |

**Path Authorization:**
- Inside `~/SAM/` working directory: auto-approved
- Outside working directory: requires user confirmation

### Web Operations

| Operation | What It Does |
|-----------|-------------|
| `research` | Multi-source web research with automatic memory storage |
| `retrieve` | Access previously stored research |
| `web_search` | Search the web (SerpAPI when enabled, Google, DuckDuckGo, Keenable; opt-in WebRouter) |
| `serpapi` | Direct SerpAPI access (Google, Google News, Google Images, Bing, Amazon, eBay, TripAdvisor, Walmart, Yelp) |
| `scrape` | Full WebKit page rendering with JavaScript support |
| `fetch` | Fast HTTP fetch without JavaScript |

**Research** is SAM's most powerful web tool. It conducts multi-source research, synthesizes findings, and stores results in conversation memory for future reference.

**Web search keys (Preferences > Web Search):** Google Programmable Search and Keenable keys are entered in Preferences > Web Search and stored in the macOS Keychain. Each still reads its environment variable (`GOOGLE_SEARCH_API_KEY`, `GOOGLE_SEARCH_ENGINE_ID`, `KEENABLE_API_KEY`) as a fallback for setups made before the pane existed; a stored key wins. DuckDuckGo is always available and needs no key. The Bing provider was removed: Microsoft retired the Bing Search APIs on 11 August 2025.

**Google Custom Search (shutting down 1 Jan 2027):** Google has closed the Custom Search JSON API to new customers, and existing customers have until 1 January 2027 to transition ([overview](https://developers.google.com/custom-search/v1/overview)). The Google provider keeps working until then. **SerpAPI is the recommended replacement** - enable it in Preferences > SerpAPI and enter your key there; when enabled, `web_search` and `research` query it alongside the other available providers (Google engine for web results, Google News and Google Images for news and images). Microsoft retired the Bing Search APIs on 11 August 2025, so Bing is not an option; the opt-in providers below cover keyless search.

**WebRouter search (opt-in):** install the [WebRouter](https://github.com/Nimbleway/webrouter) CLI (`uv tool install "webrouter>=0.18"`; it is a developer preview, so its CLI may change before 1.0) and set `WEBROUTER_PATH` to the `webrouter` executable in SAM's environment, for example `launchctl setenv WEBROUTER_PATH "$HOME/.local/bin/webrouter"` before starting SAM. It needs no API key: it tries several keyless search APIs in turn, and uses a search backend key already in SAM's environment (such as `BRAVE_SEARCH_API_KEY` or `TAVILY_API_KEY`) first. Only those keys, proxy settings and `WEBROUTER_*` variables are passed to the CLI; SAM's other credentials are not. Queries go to whichever search API answers, under that API's terms. This provider does not apply SAM's safe-search or language settings. Leave `WEBROUTER_PATH` unset to keep it off.

### Document Operations

| Operation | What It Does |
|-----------|-------------|
| `document_import` | Import PDF, DOCX, XLSX, or TXT files into the conversation |
| `document_create` | Generate PDF, DOCX, PPTX, TXT, Markdown, RTF, or XLSX files |
| `get_doc_info` | Get document metadata |

Imported documents are chunked and indexed with vector embeddings for semantic search.

### Memory Operations

| Operation | What It Does |
|-----------|-------------|
| `search_memory` | Semantic search across conversation memories |
| `store_memory` | Save important information for later recall |
| `list_collections` | List available memory collections |
| `recall_history` | Recall conversation history by topic |
| `store` | Store key-value pair (key, content) |
| `retrieve` | Get stored value by key |
| `search_kv` | Search key-value store |
| `list_keys` | List all stored keys |
| `delete_key` | Delete a key from the store |
| `add_discovery` | Add a discovery to long-term memory |
| `add_solution` | Add a solution to long-term memory |
| `add_pattern` | Add a pattern to long-term memory |
| `ltm_stats` | Show long-term memory statistics |
| `prune_ltm` | Prune old long-term memory entries |

### Todo Operations

| Operation | What It Does |
|-----------|-------------|
| `read` | Get current task list |
| `write` | Create or replace task list |
| `update` | Update task status |
| `add` | Add new tasks |

The AI uses todos to track multi-step work. It creates a plan, marks tasks in-progress as it works, and marks them complete as it finishes.

### Math Operations

| Operation | What It Does |
|-----------|-------------|
| `calculate` | Evaluate mathematical expressions via Python |
| `compute` | Run arbitrary Python code for complex calculations |
| `convert` | Unit conversions (temperature, length, weight, volume, speed, data, time) |
| `formula` | Named financial and practical formulas |

**Available Formulas:**
tip, mortgage, bmi, compound_interest, percentage, markup, discount, area_circle, area_rectangle, volume_cylinder, speed_distance_time, sales_tax, gpa, fuel_cost, cooking, retirement, debt_payoff, debt_strategy, budget, loan_comparison, savings_goal, net_worth, paycheck, and inflation.

All math is computed by a real Python 3 interpreter - no AI approximation.

### Image Generation

| Operation | What It Does |
|-----------|-------------|
| `generate` | Generate images from text descriptions |
| `list_models` | List available models on the ALICE server |

Connects to a remote [ALICE](https://github.com/SyntheticAutonomicMind/ALICE) server for GPU-accelerated Stable Diffusion image and audio generation. Supports multiple models, automatic model discovery, and server health monitoring.

### Music Operations

| Operation | What It Does |
|-----------|-------------|
| `generate` | Generate music/audio from text prompts |
| `list_models` | List available audio generation models on the ALICE server |

Connects to a remote [ALICE](https://github.com/SyntheticAutonomicMind/ALICE) server for GPU-accelerated music and audio generation:

- **Stable Audio Open 1.0** - 47 seconds of stereo audio at 44.1 kHz from text prompts
- **MiniMax Music 3** - Up to 6-minute songs with lyrics and structured music descriptions
- **Instrumental generation** - MiniMax Music 3 supports `is_instrumental=true` with vocal activity detection and seed retry to prevent vocal leakage
- **Automatic model discovery** - Detects audio models loaded on the ALICE server
- **Health monitoring** - Connection status and server availability
- **No local GPU required** - Generation happens on the ALICE server

### User Collaboration

| Operation | What It Does |
|-----------|-------------|
| `request_input` | Pause and ask the user a question |

Used by the AI when it needs clarification, confirmation for destructive operations, or user decisions.

### Calendar Operations

Uses EventKit to work with calendars and reminders.

**Calendar operations**
- `list_events`
- `create_event`
- `search_events`
- `delete_event`

**Reminder operations**
- `list_reminders`
- `create_reminder`
- `complete_reminder`
- `delete_reminder`
- `list_reminder_lists`

### Contacts Operations

Uses the Contacts framework.

**Operations**
- `search`
- `get_contact`
- `create_contact`
- `update_contact`
- `list_groups`
- `search_group`

### Notes Operations

Works with Apple Notes.

**Operations**
- `search`
- `get_note`
- `create_note`
- `list_folders`
- `list_notes`
- `append_note`

### Spotlight Search

Uses macOS Spotlight for file and metadata search.

**Operations**
- `search`
- `search_content`
- `search_metadata`
- `file_info`
- `recent_files`

### Weather Operations

Uses Open-Meteo and SAM's configured location information.

**Operations**
- `current`
- `forecast`
- `hourly`

---

## Memory System

### Vector RAG (Retrieval-Augmented Generation)

SAM uses vector embeddings to index conversations and documents for semantic search. This means you can find information by meaning, not just keywords.

**How it works:**
1. Text is split into chunks
2. Each chunk gets a vector embedding via Apple's NaturalLanguage framework
3. Embeddings are stored in a per-conversation SQLite database
4. Queries are embedded and matched against stored vectors
5. Top matches are returned with similarity scores

### Cross-Conversation Search

Search across all conversations simultaneously. The search interface uses the same semantic matching to find relevant discussions regardless of exact wording.

### Document Import and Search

Import documents into any conversation. The content is chunked, embedded, and stored for semantic retrieval. You can then ask questions about the document naturally.

**Supported Formats:** PDF, DOCX, XLSX, TXT, MD, CSV

### Context Window Management

SAM uses context archival to manage long conversations:
- Messages are archived to a per-conversation SQLite database when the context window fills
- Archived chunks include summaries, key topics, and timestamps
- Semantic search retrieves relevant archived context automatically
- Pinned messages are preserved and always included in context
- Dynamic context sizing based on model limits

### Long-Term Memory (LTM)

SAM includes a persistent long-term memory system that survives across conversations and sessions:

- **Discoveries** - Key insights and facts learned during conversations
- **Solutions** - Problem-solving approaches that worked
- **Patterns** - Recurring patterns and best practices identified
- **Key-Value Store** - Persistent session storage for arbitrary data
- **Auto-pruning** - Configurable retention policies to manage storage

---

## Voice Control

### Wake Word Detection

Say "Hey SAM" to activate voice input. Uses Apple's on-device speech recognition for privacy.

### Speech-to-Text

Real-time speech transcription using Apple's Speech framework. All processing happens on-device.

### Text-to-Speech

SAM speaks responses aloud using macOS native voices:
- **Streaming TTS** - Starts speaking as soon as the first sentence is ready
- **Markdown stripping** - Removes formatting before speaking
- **Voice selection** - Choose from any installed macOS voice
- **Speed control** - Adjustable rate from 0.5x to 1.5x

### Audio Device Management

Select specific input (microphone) and output (speaker) devices. SAM detects all connected audio devices and updates the list when devices change.

### Conversation/Relay Mode

- **Relay mode** - Configurable timeout for continuous voice interaction
- **Hands-free workflows** - Extended voice sessions without re-triggering wake word

---

## Image and Audio Generation (ALICE)

Connect to a remote [ALICE](https://github.com/SyntheticAutonomicMind/ALICE) server for Stable Diffusion image and music/audio generation:

- **Automatic model discovery** - Detects models loaded on the ALICE server
- **Multiple image model support** - SD 1.5, SDXL, FLUX, and custom models
- **Audio generation** - Stable Audio Open 1.0 (47s stereo at 44.1 kHz) and MiniMax Music 3 (up to 6-minute songs with lyrics)
- **Instrumental music** - MiniMax Music 3 supports `is_instrumental` with vocal activity detection and seed retry
- **Health monitoring** - Connection status and server availability
- **No local GPU required** - Generation happens on the ALICE server
- **In-chat display** - Generated images appear directly in the conversation

---

## Shared Topics

Cross-conversation workspaces backed by SQLite:

- **Named topics** - Create topics for projects, research areas, or any ongoing work
- **Shared workspace** - All conversations in a topic share a file directory (`~/SAM/{topic-name}/`)
- **Shared entries** - Store and retrieve data accessible to any conversation in the topic
- **Optimistic locking** - Safe concurrent access from multiple conversations
- **Audit trail** - All operations are logged
- **Topic search** - Search entries across all conversations in a topic
- **Improved context sharing** - Enhanced cross-conversation context awareness

---

## System Prompt Customization

### Built-In Personalities

SAM includes personality configurations that affect communication style:
- Tone, vocabulary, and response style
- Configurable personality traits
- Per-conversation or global settings

### Custom System Prompts

Edit the system prompt that defines SAM's behavior:
- View and modify the active system prompt
- Save custom system prompt templates
- Switch between configurations
- Component library for building modular prompts

### Mini-Prompts (Custom Instructions)

Quick-action templates for common tasks. Mini-prompts provide pre-configured instructions that you can invoke with a click instead of typing out full instructions each time. Now called "Custom Instructions" in the UI.

### System Prompt Components (Advanced)

SAM's system prompt is built from modular components (SAM Default v25+):
- **Core Identity** - WHO SAM is (helpful, accurate, approachable agent)
- **User Autonomy** - User controls session boundaries, time, attention, response length
- **Scope Honesty** - All items in user's scope get equal rigor; no unilateral scope-shrinking
- **Tool-Backed Claims** - Every specific claim must be verified by a tool call
- **Agent Identity & Completion Criteria** - "YOU ARE AN AGENT" framing with completion standards
- **Response Guidelines** - Quality standards, formatting, communication style
- **Tool Usage** - Principles for tool execution, math verification
- **Operational Modes** - Conversational vs Task Execution modes
- **Execution Standards** - Error recovery, completion criteria
- **Communication Protocol** - Style guide
- **Context & Memory** - Memory operations, document import
- **Data Visualization** - Mermaid diagram rendering rules
- **Workflow Mode** - Mode-specific guidance (when enabled)
- **Dynamic Iterations** - Iteration monitoring (when enabled)
- **Two-Phase Workflow** - Pattern recommendation
- **Sequential Lists** - Pattern guidance

---

## Performance Monitoring

Real-time metrics visible in the app:

- **Memory (RSS)** - Application memory usage
- **Inference speed** - Tokens per second for local models
- **Context usage** - Current token count vs. model limit
- **API latency** - Response time for cloud providers
- **Cost tracking** - Per-conversation API cost accumulation

---

## Auto-Updates (Sparkle)

SAM uses the Sparkle framework for automatic updates:

- **Stable channel** - Production releases (default)
- **Development channel** - Pre-release builds (opt-in in Settings)
- **Background checks** - SAM checks for updates periodically
- **Secure updates** - Code-signed and notarized builds
- **Appcast feeds** - Separate feeds for stable and development channels

---

## Mermaid Diagrams

SAM renders Mermaid diagrams inline in conversations. When the AI generates a Mermaid code block, SAM renders it as a visual diagram. Supports 15+ diagram types including flowcharts, sequence diagrams, class diagrams, state diagrams, and more.

### Interactive Diagrams

- **Click to enlarge** - Click any diagram to open in a zoomable overlay
- **Export** - Save diagrams as PNG or SVG
- **Lazy loading** - Mermaid library loads only when diagrams are present
- **Conditional rendering** - Only renders when mermaid blocks are detected

---

## Think Tags

When supported models use extended thinking (e.g., MiniMax thinking parameter), SAM displays the reasoning process in collapsible sections. You can see the AI's step-by-step reasoning without it cluttering the response.

---

## Onboarding Wizard

First-time setup experience for new users:
- **Guided provider setup** - Step-by-step AI provider configuration
- **Model selection** - Help choosing local vs cloud models
- **Feature tour** - Overview of key capabilities
- **Privacy settings** - Configure data handling preferences

---

## LoRA Training

Fine-tune local models on your own data:
- **MLX LoRA training** - Apple Silicon optimized training
- **GGUF LoRA training** - llama.cpp compatible adapter training
- **Document-based training** - Train on your conversations and documents
- **Custom datasets** - Import JSONL training data
- **Automatic quantization** - Export to GGUF for deployment

---

## Logging

SAM uses structured logging via swift-log:

- Log levels: debug, info, warning, error
- Logger labels follow `com.sam.<module>` convention
- Logs accessible via Help > Show Logs
- Useful for troubleshooting and bug reports

---

## Keyboard Shortcuts

| Shortcut | Action |
|----------|--------|
| N | New conversation |
| K | Clear current conversation |
| ⇧R | Rename conversation |
| ⇧D | Duplicate conversation |
| ⇧E | Export conversation |
| ⌫ | Delete conversation |
| F | Search conversations |
| ⇧/ | Show help |
| , | Open Settings |
| W | Close window |
| Enter | Send message |
| Shift+Enter | New line in message |

---

## Version Scheme

SAM uses date-based versioning:

- **Stable:** `YYYYMMDD.RELEASE` (e.g., `20260822.1`)
- **Development:** `YYYYMMDD.RELEASE-dev.BUILD` (e.g., `20260822.1-dev.3`)

See [VERSIONING.md](../VERSIONING.md) for details.
