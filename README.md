# Bazaar Compute Telegram Channel Plugin

Official Telegram Bot API `channel` plugin (`channel-telegram`) for Bazaar Compute 0.4.

## Capabilities
- Long polling via Telegram Bot API (`getUpdates`, `limit: 100`, 50s default timeout) with per-update persisted offset in `bazaar.kv` and `bazaar.timers`-backed request timeouts
- Private DMs, groups, supergroups, and forum topics (`message_thread_id`, `parentConversationKey` approval inheritance, topic name caching)
- Markdown -> Telegram HTML outbound formatting with code-fence-aware chunking (`<= 4096` chars) and automatic plain-text fallback
- Bot API 7.0+ `reply_parameters`, 429 `retry_after` + 5xx retries, and exact `sent` / `partial` / `unknown` delivery outcomes
- Streaming attachment download/upload via `bazaar.attachments` (50 MiB limit, `sendPhoto` -> `sendDocument` fallback, deduplicated animations, failed-download preservation)
- Per-target 4-second typing refresh loop (`setTyping`) backed by `bazaar.timers`
- Domain-neutral interactive approval/choice prompts (`promptInteraction` & `cancelInteraction`) with cryptographic callback tokens and fail-closed actor checks
- DM handle & contact resolution (`resolveDM`) and cross-bot `conversationKey`

## Install
```bash
bcn plugin install open-bazaar/plugin-channel-telegram
```
