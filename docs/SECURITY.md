<!-- SPDX-License-Identifier: CC-BY-NC-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# SAM Security and Privacy

**How SAM protects your data and privacy**

---

## Overview

SAM is designed with privacy as a core principle, not an afterthought. Your data stays on your Mac, and SAM collects zero telemetry. This document explains the security model, what data goes where, and what controls you have.

---

## Privacy Model

### Your Data Stays Local

Everything SAM stores lives on your Mac:

| Data | Location | Encrypted |
|------|----------|-----------|
| Conversations | `~/Library/Application Support/SAM/conversations/` | At rest (macOS FileVault) |
| Configuration | `~/Library/Application Support/SAM/` | At rest (macOS FileVault) |
| API keys | macOS Keychain | Yes (Keychain encryption) |
| Working files | `~/SAM/` | At rest (macOS FileVault) |
| Local models | `~/Library/Caches/sam/models/` | At rest (macOS FileVault) |
| LTM database | `~/Library/Application Support/SAM/ltm.db` | At rest (macOS FileVault) |

SAM does not maintain any cloud storage, remote databases, or sync services.

### Zero Telemetry

SAM collects no usage data. There are no analytics, no crash reporters, no phone-home behaviors. The only network traffic SAM generates is:

1. **AI provider requests** - When you use a cloud AI provider, your messages are sent to that provider's API
2. **Update checks** - SAM checks for updates via Sparkle (can be disabled)
3. **Web operations** - When you explicitly ask SAM to search or fetch web pages. Search queries go to the search providers you have configured. SerpAPI (on only when enabled in Preferences, with the key stored in the Keychain) sends the query to serpapi.com, which submits it to the selected search engine under SerpAPI's terms. The optional Keenable provider (on only when enabled in Preferences and a Keenable key is stored or `KEENABLE_API_KEY` is set) logs each query and its results on Keenable's default data policy, with no fixed retention period; zero data retention is an Enterprise option (see [Keenable data and privacy](https://docs.keenable.ai/data-privacy)). The optional WebRouter provider (on only when enabled in Preferences and the configured path - or `WEBROUTER_PATH` - names a `webrouter` executable) runs that local CLI, which sends the query to whichever search API answers it, under that API's own terms; WebRouter itself sends no telemetry, and the CLI only receives an allowlist of environment variables (search-backend keys, proxy settings and `WEBROUTER_*`), not SAM's other credentials.
4. **ALICE image and audio generation** - When you generate images or music, requests go to your ALICE server

### What Cloud Providers See

When you use a cloud AI provider (OpenAI, GitHub Copilot, DeepSeek, Google Gemini, MiniMax, OpenRouter):

- **Sent:** Your message, relevant conversation context, system prompt, and tool call results
- **Not sent:** Other conversations, imported documents (only relevant chunks), local files (unless part of active context), your settings, or any other data

Each provider has their own data retention and privacy policies. SAM minimizes what's sent by using context management to include only relevant information.

### Local Models See Nothing External

When you use local models (MLX, llama.cpp), all processing happens on your Mac. Zero data leaves your machine.

---

## Application Security

### Runtime Environment

SAM runs as a standard macOS application with hardened runtime:

| Security Feature | Status |
|-----------------|--------|
| **Hardened Runtime** | Enabled |
| **Code Signing** | Developer ID signed |
| **Notarization** | Apple notarized |
| **App Sandbox** | Not sandboxed (requires server capabilities and unrestricted file access) |

SAM is not sandboxed because it needs unrestricted file system access for its tool system. This is standard for developer tools and productivity applications distributed outside the App Store.

### Entitlements

SAM requests minimal entitlements:

| Entitlement | Why |
|------------|-----|
| **Keychain access** | Secure storage for API keys |
| **JIT compilation** | Required for MLX and llama.cpp model inference |
| **Unsigned executable memory** | Required for MLX Metal operations |
| **Disable library validation** | Required for MLX framework loading |

These entitlements are necessary for local model inference on Apple Silicon. They do not grant SAM access to other applications' data or keychain items.

### API Key Storage

API keys are stored in the macOS Keychain using the app's keychain access group. The Keychain provides:

- Hardware-backed encryption on Apple Silicon
- Access control (only SAM can read SAM's keys)
- Automatic locking when the Mac sleeps or locks

API keys are never written to plain text files, logs, or configuration files on disk.

The search provider key (`KEENABLE_API_KEY`) is stored in the Keychain like every other key, entered in Preferences > Web Search. An environment variable with the same name is read as a fallback when nothing is stored, for setups made before the pane existed. The WebRouter path is not a secret: it points at a locally installed CLI and is stored in UserDefaults, with `WEBROUTER_PATH` as a fallback.

---

## Tool Authorization

### Path-Based Authorization

SAM's tool system uses path-based authorization to control file access:

- **Inside working directory** (`~/SAM/`): All file operations are auto-approved
- **Outside working directory**: The AI must request permission through `user_collaboration` before accessing files

This means the AI can freely read, write, and manage files within its workspace, but cannot touch your Desktop, Documents, or other personal folders without explicit approval.

### Working Directory Structure

```
~/SAM/
├── conversation-1/    # Files for conversation 1
├── conversation-2/    # Files for conversation 2
├── my-project/        # Shared Topic workspace
└── ...
```

Each conversation gets an isolated workspace. Shared Topics get named directories.

### Tool Privacy Controls

SAM includes privacy controls for tools that access sensitive data:

- **Calendar/Contacts/Notes** - Require macOS permission prompts (EventKit, Contacts framework)
- **Spotlight** - Uses system Spotlight index, respects macOS privacy settings
- **File operations** - Strict working directory enforcement
- **Web operations** - Only executed when explicitly requested

### What Tools Can and Cannot Do

**Can do (auto-approved):**
- Read/write files in `~/SAM/`
- Search the web
- Perform calculations
- Create documents in the working directory
- Access imported document content

**Requires permission:**
- Access files outside `~/SAM/`
- Any operation the AI determines needs user confirmation
- Calendar, Contacts, Notes access (macOS permission prompt)

**Cannot do:**
- Access other applications' data
- Modify system files
- Install software
- Access the Keychain (except through SAM's own key management)

---

## Data Retention

### Conversations

Conversations are stored indefinitely until you delete them. There is no automatic expiration.

### Imported Documents

Imported document content (text chunks and vector embeddings) is stored in the conversation's vector database. Deleting the conversation deletes the imported document data.

### Long-Term Memory

LTM entries are stored indefinitely until pruned. Use `prune_ltm` tool or configure auto-pruning (default 90 days, max 50 entries per type).

### Configuration Backups

SAM creates automatic backups of configuration files using atomic write operations (temp file -> rename). Old backups are not automatically cleaned up.

### Clearing All Data

To remove all SAM data from your Mac:

1. Quit SAM
2. Delete `~/Library/Application Support/SAM/`
3. Delete `~/SAM/`
4. Delete `~/Library/Caches/sam/models/` (local models)
5. Remove SAM's Keychain entries (search for "syntheticautonomicmind" in Keychain Access)
6. Delete SAM.app from Applications

---

## Update Security

SAM uses the Sparkle framework for automatic updates:

- **Code signed** - All updates are signed with the developer's code signing identity
- **Notarized** - Updates are notarized by Apple
- **Appcast verification** - Update metadata is verified before installation
- **Separate channels** - Stable and development update feeds are separate
- **Optional** - Auto-updates can be disabled in Settings

---

## Security Framework

SAM includes a dedicated SecurityFramework module (`Sources/SecurityFramework/`) that provides:

- **Path authorization** - Working directory enforcement
- **Security operations** - Centralized security checks
- **Audit logging** - Tool access logging

---

## Reporting Security Issues

If you discover a security vulnerability in SAM, please report it responsibly:

1. **Do not** open a public GitHub issue
2. Contact the maintainer directly via the security contact listed on the [GitHub repository](https://github.com/SyntheticAutonomicMind/SAM)
3. Include details about the vulnerability and steps to reproduce
4. Allow reasonable time for a fix before public disclosure

---

## See Also

- [project-docs/SECURITY_SPECIFICATION.md](../project-docs/SECURITY_SPECIFICATION.md) - Detailed security architecture
- [project-docs/API_AUTHENTICATION.md](../project-docs/API_AUTHENTICATION.md) - Authentication implementation
- [SAM.entitlements](../SAM.entitlements) - Application entitlements
