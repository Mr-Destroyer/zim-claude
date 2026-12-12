<div align="center">

```
███████╗██╗███╗   ███╗    ██████╗██╗      █████╗ ██╗   ██╗██████╗ ███████╗
╚══███╔╝██║████╗ ████║   ██╔════╝██║     ██╔══██╗██║   ██║██╔══██╗██╔════╝
  ███╔╝ ██║██╔████╔██║   ██║     ██║     ███████║██║   ██║██║  ██║█████╗  
 ███╔╝  ██║██║╚██╔╝██║   ██║     ██║     ██╔══██║██║   ██║██║  ██║██╔══╝  
███████╗██║██║ ╚═╝ ██║   ╚██████╗███████╗██║  ██║╚██████╔╝██████╔╝███████╗
╚══════╝╚═╝╚═╝     ╚═╝    ╚═════╝╚══════╝╚═╝  ╚═╝ ╚═════╝ ╚═════╝ ╚══════╝
```

### `claude` — but the bill says `0 theos`.

**Claude Code's entire agent loop, running on DeepAI Code's free tier.**
Same binary. Same flags. Same subcommands. Same TUI. Same tool loop.
Different endpoint, different invoice.

<p>
<a href="#0x06--install"><img src="https://img.shields.io/badge/platform-Linux%20%C2%B7%20macOS%20%C2%B7%20Windows-2f81f7?style=flat-square" alt="Platform"></a>
<a href="#0x03--the-catalogue"><img src="https://img.shields.io/badge/DeepAI%20Code-32%20models%20%C2%B7%2011%20free-00c853?style=flat-square" alt="32 models, 11 free"></a>
<a href="#0x02--the-protocol-bridge"><img src="https://img.shields.io/badge/tool%20loop-native%20tool__calls-6f42c1?style=flat-square" alt="Native tool calling"></a>
<a href="#0x03--the-catalogue"><img src="https://img.shields.io/badge/cost-0%20theos%20per%20call-00c853?style=flat-square" alt="Free"></a>
<a href="#0x01--architecture"><img src="https://img.shields.io/badge/proxy-stdlib--only%20Python-d29922?style=flat-square" alt="Stdlib-only Python proxy"></a>
<a href="#0x0b--notes-for-maintainers"><img src="https://img.shields.io/badge/tests-33%20unit%20%2B%2078%20static-2f81f7?style=flat-square" alt="Tests"></a>
</p>

<img src="screenshots/screenshot-1-zim-claude.png" alt="zim-claude running in a terminal" width="640">

</div>

---

> ### TL;DR
>
> ```bash
> git clone <this repo> zim-claude && cd zim-claude && ./install.sh
> zim-claude
> ```
>
> That is the whole thing. It finds the DeepAI key the DeepAI Code app already
> saved, starts a 1,100-line stdlib-only Python proxy on loopback, points one
> `claude` process at it, and hands you the normal Claude Code TUI. When you
> exit, the proxy dies. Nothing global is touched. **No prompt emulation, no
> fence parser, no splitter** — DeepAI speaks native `tool_calls`, so the agent
> loop is real.

---

## 0x00 — The exploit, in one paragraph

Claude Code is not a model. It is a **client** — a very good one — that speaks
exactly one wire protocol: the **Anthropic Messages API** (`POST /v1/messages`,
SSE out). It reads `ANTHROPIC_BASE_URL` and will happily talk to anything that
answers that protocol correctly.

DeepAI Code is not Anthropic. It is an **OpenAI Chat Completions** endpoint at
`https://api.deepai.org/deepai_code/chat/completions`, and it has **no**
`/v1/messages` route at all. Point `ANTHROPIC_BASE_URL` at it and every single
turn 404s.

So the exploit is not a jailbreak, a leaked key, or a patched binary. It is a
**protocol adapter**: 1,100 lines of dependency-free Python that sits on
loopback, accepts Anthropic Messages, and re-emits them as OpenAI Chat
Completions — including the part everyone else gets wrong, the **tool loop**.

```
   ┌───────────────────────────────────────────────────────────────────────┐
   │                                                                       │
   │   Claude Code  ──[ Anthropic Messages ]──▶  adapter  ──[ OpenAI ]──▶  │
   │   (unmodified)                              (1 file)      Chat        │
   │                                                                       │
   │   The client never learns it is not talking to Anthropic.             │
   │   The upstream never learns it is not talking to the DeepAI app.      │
   │                                                                       │
   └───────────────────────────────────────────────────────────────────────┘
```

The reason this is not a hack in the pejorative sense: **DeepAI Code is a real
OpenAI-compatible endpoint with real native tool calling.** The previous route
this package used (CanTrust) had *no* tool calling — it stripped `tool_calls`
from responses while still reporting `finish_reason: "tool_calls"`, and rejected
`role: "tool"` outright. That proxy had to **emulate** the agent loop in the
prompt: tool schemas rendered into the system prompt, the model asked to answer
with a fenced `tool_call` block, and a streaming splitter holding back backticks
so a fence never leaked to the client. It worked. It was also a house of cards.

DeepAI does none of that. `tools` is honoured. `tool_choice` is honoured in all
three forms. Parallel calls work. `role: "tool"` is accepted. So the adapter
translates **structurally** and gets out of the way.

---

## 0x01 — Architecture

### The process tree

```
  your shell
      │
      └── zim-claude                    ← bash, ~888 lines
            │   resolves key, fetches catalogue, picks model,
            │   writes /model settings, starts proxy, exports ANTHROPIC_*
            │
            ├── zim-claude-deepai-proxy  ← python3, ~1143 lines, stdlib only
            │      binds 127.0.0.1:<random>
            │      dies when the wrapper dies (--parent-pid)
            │
            └── claude                   ← the real Claude Code binary
                   ANTHROPIC_BASE_URL=http://127.0.0.1:<port>
                   ANTHROPIC_AUTH_TOKEN=<deepai key>
                   ANTHROPIC_API_KEY=""     ← load-bearing, see 0x0B
                   ANTHROPIC_MODEL=deepai/glm-5.3-flash
                   CLAUDE_CODE_AUTO_COMPACT_WINDOW=<from catalogue>
```

No daemon. No systemd unit. No `~/.claude/settings.json` mutation. No shell
profile edit. The proxy is a **child of the wrapper**, listens on **loopback
only**, and is killed when `claude` exits. A plain `claude` in another terminal
is completely untouched.

### The wire, end to end

```
   ┌───────────────────────────────────────────────────────────────────────────────┐
   │ zim-claude   (bash, ~888 lines)                                               │
   │ resolve key -> fetch catalogue -> pick model -> write /model settings         │
   │ -> start the proxy -> export ANTHROPIC_* -> run claude -> stop the proxy      │
   └───────────┬────────────────────────────────────────────────┬──────────────────┘
               │                                                │
               ▼                                                ▼
   ┌──────────────────────────────┐                 ┌──────────────────────────────┐
   │ zim-claude-deepai-proxy      │                 │ claude   (unmodified)        │
   │ 127.0.0.1:<random port>      │                 │ ANTHROPIC_BASE_URL=          │
   │ stdlib-only Python           │                 │   http://127.0.0.1:<port>    │
   │ dies with the wrapper        │◀────────────────┤ ANTHROPIC_MODEL=             │
   │                              │  Anthropic      │   deepai/glm-5.3-flash       │
   │                              │  Messages       │ ANTHROPIC_API_KEY=""         │
   └───────────┬──────────────────┘                 └──────────────────────────────┘
               │
               ▼ OpenAI Chat Completions
   ┌───────────────────────────────────────────────────────────────────────────────┐
   │ api.deepai.org                                                                │
   │ POST /deepai_code/chat/completions                                            │
   │ api-key  ·  X-DeepAI-Code-Theos: 7  ·  X-DeepAI-Code-Instance: 000...0        │
   │ X-DeepAI-Code-Machine: sha256(machine id)                                     │
   │ 32 text models  ·  11 free  ·  native tool_calls  ·  SSE streaming            │
   └───────────────────────────────────────────────────────────────────────────────┘
```

### The request lifecycle, as a sequence

```
  claude                        zim-claude                    proxy                       api.deepai.org
  ┼                             ┼                             ┼                           ┼
  │                             │                             │                           │
  │                             ├─────────────────────────────▶                           │
  │                             │ spawn --port 0              │                           │
  │                             ◀─────────────────────────────┤                           │
  │                             │ bind 127.0.0.1:N            │                           │
  │                             ◀─────────────────────────────┤                           │
  │                             │ port file written           │                           │
  │                             ├─────────────────────────────▶                           │
  │                             │ GET /healthz                │                           │
  │                             ◀─────────────────────────────┤                           │
  │                             │ 200 ok                      │                           │
  ◀─────────────────────────────┤                             │                           │
  │ ANTHROPIC_* env             │                             │                           │
  │                             │                             │                           │
  ├───────────────────────────────────────────────────────────▶                           │
  │ POST /v1/messages           │                             │                           │
  │                             │                             │ translate:                │
  │                             │                             │   system + turns          │
  │                             │                             │   tool_use -> tool_calls  │
  │                             │                             │   tool_result -> tool     │
  │                             │                             │   stream: true (always)   │
  │                             │                             │   strip deepai/ prefix    │
  │                             │                             │                           │
  │                             │                             ├───────────────────────────▶
  │                             │                             │ POST /deepai_code/chat/...│
  │                             │                             │                           │
  │                             │                             ◀───────────────────────────┤
  │                             │                             │ SSE delta.content         │
  ◀───────────────────────────────────────────────────────────┤                           │
  │ SSE content_block_delta     │                             │                           │
  │                             │                             ◀───────────────────────────┤
  │                             │                             │ SSE delta.tool_calls      │
  ◀───────────────────────────────────────────────────────────┤                           │
  │ SSE block start (tool_use)  │                             │                           │
  ◀───────────────────────────────────────────────────────────┤                           │
  │ SSE input_json_delta        │                             │                           │
  ◀───────────────────────────────────────────────────────────┤                           │
  │ SSE message_stop            │                             │                           │
  │                             │                             │                           │
  │ (tool runs locally; loop repeats)                         │                           │
  │                             │                             │                           │
  ├─────────────────────────────▶                             │                           │
  │ exit                        │                             │                           │
  │                             ├─────────────────────────────▶                           │
  │                             │ SIGTERM                     │                           │
  │                             │ port file unlink            │                           │
  │                             │                             ✝                           │
```

### The whole thing is three files

| File | Role | Lines | Deps |
|---|---|---:|---|
| `scripts/zim-claude` | the wrapper: key, catalogue, picker, proxy lifecycle, hand-off | ~888 | bash, curl, base64 |
| `scripts/zim-claude-deepai-proxy` | the translation layer: Anthropic ⇄ OpenAI, native tools, SSE | ~1143 | **python3 stdlib only** |
| `scripts/zim-claude-update.sh` | background self-updater | ~175 | git |

> **Why stdlib-only matters.** `litellm[proxy]` requires `rich<14.0`; `textual`
> 8.x requires `rich>=14.2`. An environment holding both cannot resolve at all.
> The DeepAI proxy never joins that venv, so it can never be broken by it.

---

## 0x02 — The protocol bridge

### The translation matrix

Every row below is a real transformation the proxy performs, in both directions.

| Anthropic (Claude Code sends) | OpenAI (DeepAI receives) | Notes |
|---|---|---|
| `system: "…"` or `system: [{type:"text"}]` | `messages[0] = {role:"system"}` | flattened to a string |
| `messages[].content: "…"` | `content: "…"` | passthrough |
| `content: [{type:"text"}]` | `content: "…"` | joined |
| `content: [{type:"image", source:{…}}]` | `content: [{type:"image_url", image_url:{url}}]` | base64 → `data:` URI |
| `{type:"tool_use", id, name, input}` | `{role:"assistant", tool_calls:[{id, type:"function", function:{name, arguments}}]}` | `input` → JSON **string** |
| `{type:"tool_result", tool_use_id, content}` | `{role:"tool", tool_call_id, content}` | the loop is native |
| `tools: [{name, description, input_schema}]` | `tools: [{type:"function", function:{name, description, parameters}}]` | schema renamed |
| `tool_choice: {type:"auto"}` | `"auto"` | |
| `tool_choice: {type:"any"}` | `"required"` | |
| `tool_choice: {type:"tool", name}` | `{type:"function", function:{name}}` | |
| `tool_choice: {type:"none"}` | `"none"` | |
| `max_tokens` | `max_tokens` | |
| `temperature`, `top_p` | same | |
| `stop_sequences` | `stop` | |
| `stream: true` | `stream: true` | **always set explicitly** |
| `model: "deepai/glm-5.3-flash"` | `model: "glm-5.3-flash"` | prefix stripped |
| `model: "claude-sonnet-4-5"` (invented) | session model | tier names remapped |

And back:

| OpenAI (DeepAI returns) | Anthropic (Claude Code receives) |
|---|---|
| `delta.content` | `content_block_delta` / `text_delta` |
| `delta.tool_calls[].function.arguments` | `content_block_start(tool_use)` + `input_json_delta` |
| `finish_reason: "tool_calls"` | `stop_reason: "tool_use"` |
| `finish_reason: "stop"` | `stop_reason: "end_turn"` |
| `finish_reason: "length"` | `stop_reason: "max_tokens"` |
| `usage.prompt_tokens` | `usage.input_tokens` |
| `usage.completion_tokens` | `usage.output_tokens` |
| `{"error":{…}}` | Anthropic error envelope |

### The tool loop, side by side

```
  Anthropic (Claude Code)                    OpenAI (DeepAI)
  ─────────────────────────────────────────────────────────────────────
  {"type":"tool_use",                        {"role":"assistant",
   "id":"toolu_1",                     ──▶    "content":null,
   "name":"read_file",                        "tool_calls":[{
   "input":{"path":"a.txt"}}                   "id":"toolu_1",
                                               "type":"function",
                                               "function":{
                                                 "name":"read_file",
                                                 "arguments":"{\"path\":\"a.txt\"}"}}]}

  {"type":"tool_result",                     {"role":"tool",
   "tool_use_id":"toolu_1",            ──▶    "tool_call_id":"toolu_1",
   "content":"hello"}                         "content":"hello"}
  ─────────────────────────────────────────────────────────────────────
```

No prompt contract. No fence parser. No splitter. Structured JSON in,
structured JSON out.

### Proof: measured against the live endpoint

Tested 2026-12-11 against **every free model** in the catalogue:

| Capability | Result | Consequence for the proxy |
|---|---|---|
| `tools` array | ✅ accepted, `finish_reason: "tool_calls"`, populated `message.tool_calls` | no emulation needed |
| `tool_choice: "required"` | ✅ honoured | forced tool use works |
| `tool_choice: "none"` | ✅ honoured | "answer without tools" works |
| `tool_choice: {type:function,name}` | ✅ honoured | pinned tool works |
| parallel calls | ✅ two `tool_calls` in one assistant turn | multi-file edits work |
| `role: "tool"` + `tool_call_id` | ✅ accepted | **the loop is native** |
| content arrays with `image_url` | ✅ accepted | screenshots work |
| SSE streaming | ✅ `delta.content` **and** `delta.tool_calls` | live TUI works |

### What changed, versus the old route

```
  capability                        CanTrust (old)      DeepAI (now)
  ─────────────────────────────────────────────────────────────────────
  tools array                       ✗ rejected          ✓ honoured
  tool_choice                       ✗ ignored           ✓ all 3 forms
  parallel tool calls               ✗ no                ✓ yes
  role: "tool"                      ✗ rejected          ✓ accepted
  content arrays                    ✗ refused           ✓ accepted
  image_url parts                   ✗ no                ✓ yes
  finish_reason: tool_calls         ⚠ lied (stripped)   ✓ truthful
  ─────────────────────────────────────────────────────────────────────
  proxy strategy                    prompt emulation    structural
  fence parser                      required            none
  streaming splitter                required            none
  tokens spent on tool schemas      ~2-4k per turn      ~0
  ─────────────────────────────────────────────────────────────────────
```

### Two endpoint quirks the proxy handles

**① `stream` defaults to `true`.**

A request that omits it gets an **SSE body even when the client asked for one
JSON object**. This is exactly the kind of thing that produces a "DeepAI
returned a non-JSON response" error on a non-streaming turn. Every request the
proxy sends sets `stream` explicitly, and the fake upstream in the test suite
enforces the same rule so a regression fails in CI instead of in front of a user.

**② The model id is prefixed on the harness side, bare on the wire.**

```
  harness says:   deepai/glm-5.3-flash
  upstream wants: glm-5.3-flash
                  └──────────────┘  prefix stripped in upstream_model()
```

Anthropic tier names Claude Code invents for background calls
(`claude-sonnet-4-5`, `sonnet`, `haiku`) are mapped to the session's model,
because DeepAI has no such ids and would 400.

### The headers the DeepAI Code app sends

Every request carries the same lane headers the desktop app does. The endpoint
answers **`426 lane_version_unsupported`** when they are missing or stale.

```
  api-key:                  <your deepai key>
  X-DeepAI-Code-Theos:      7                    ← lane/build version
  X-DeepAI-Code-Instance:   00000000000000000000000000000000
  X-DeepAI-Code-Machine:    sha256(machine id)   ← Linux: /etc/machine-id
                                                 ← Windows: registry MachineGuid
```

---

## 0x03 — The catalogue

[DeepAI Code](https://api.deepai.org) is the desktop app's inference backend,
and its models are reachable directly. The catalogue currently lists **32 text
models, 11 of them free** (`theosPerRequest == "0"` — zero Theos per call,
unmetered).

```
  ┌──────────────────────────────────────────────────────────────────────┐
  │  GET https://api.deepai.org/deepai_code/models                       │
  │                                                                      │
  │  key-gated  ·  not public  ·  not under /v1  ·  {"models": [...]}    │
  │                                                                      │
  │  each entry:  id · name · theosPerRequest · contextWindow            │
  │               maxTokens · input: ["text"] | ["text","image"]         │
  └──────────────────────────────────────────────────────────────────────┘
```

The wrapper keeps only entries that accept `text` input — the catalogue also
advertises **image-only models**, which Claude Code cannot drive.

### The free tier — 11 models, 0 theos

| Model id | Name | Context | Max output |
|---|---|---:|---:|
| `deepai/glm-5.3-flash` | GLM 5.3 Flash | 320k | 131k |
| `deepai/deepseek-v4.1-flash` | DeepSeek V4.1 Flash 1017 | 320k | 131k |
| `deepai/qwen-3.8-flash` | Qwen 3.8 Flash | 320k | 128k |
| `deepai/minimax-m3.1-flash` | MiniMax M3.1 Flash | 320k | 131k |
| `deepai/muse-ember` | Muse Ember 1.1 | **1.0M** | 131k |
| `deepai/gpt-6-luna` | GPT-6 Luna | 320k | 128k |
| `deepai/claude-haiku-5-5` | Claude Haiku 5.5 | 95k | 64k |
| `deepai/mimo-2.6-flash` | MiMo 2.6 Flash | 320k | 131k |
| `deepai/inkling-2-mini` | Inkling 2 Mini | 320k | 131k |
| `deepai/glyph-cluster` | Glyph Cluster | 256k | 131k |
| `deepai/deepai-cyber` | DeepAI Cyber | 320k | 131k |

### The paid tier — 21 models, 1–40 theos

Paid models answer on the **same endpoint** but spend Theos per call. The picker
shows the cost, so you always know what you are choosing.

| Model id | Name | Theos/call | Context | Max output |
|---|---|---:|---:|---:|
| `deepai/mimo-2.6-pro` | MiMo 2.6 Pro | 1 | 320k | 131k |
| `deepai/minimax-m3` | MiniMax M3 | 2 | 320k | 131k |
| `deepai/deepseek-v4.1-flash-fast` | DeepSeek V4.1 Flash 1017 Fast | 2 | 320k | 131k |
| `deepai/ergo-1.0` | Ergo 1.0 | 2 | 320k | 131k |
| `deepai/glm-5.3` | GLM 5.3 | 3 | 320k | 131k |
| `deepai/kimi-k3` | Kimi K3 | 3 | 320k | 131k |
| `deepai/kimi-k3.1-pro` | Kimi K3.1 Pro | 3 | 320k | 131k |
| `deepai/minimax-m4` | MiniMax M4 | 3 | 320k | 131k |
| `deepai/step-5` | Step 5 | 3 | 320k | 64k |
| `deepai/glm-5.4` | GLM 5.4 | 4 | 320k | 128k |
| `deepai/muse-spark-1.3` | Muse Spark 1.3 | 6 | 320k | 131k |
| `deepai/gemini-4-hydrogen` | Gemini 4 Hydrogen | 8 | 320k | 131k |
| `deepai/gpt-6.2-sol` | GPT-6.2 Sol | 10 | 320k | 128k |
| `deepai/gemini-4-carbon` | Gemini 4 Carbon | 10 | 320k | 131k |
| `deepai/claude-sonnet-5-5` | Claude Sonnet 5.5 | 10 | 320k | 64k |
| `deepai/gemini-4-neon` | Gemini 4 Neon | 12 | 320k | 131k |
| `deepai/claude-opus-5-5` | Claude Opus 5.5 | 15 | 320k | 64k |
| `deepai/muse-wonder` | Muse Wonder | 15 | 320k | 131k |
| `deepai/qwen-3.8-max-prime` | Qwen 3.8 Max Prime | 15 | 320k | 131k |
| `deepai/claude-fable-5-2` | Claude Fable 5.2 | 20 | 320k | 64k |
| `deepai/gpt-6.2-astra` | GPT-6.2 Astra | 40 | 320k | 128k |

### Chart: Theos per call

```
  Theos per call, by model
  ─────────────────────────────────────────────────────────────────────────
  free  ████████████████████████████████████████████████  11 models · 0 theos
    1   ██                                                mimo-2.6-pro
    2   ████                                              minimax-m3 · deepseek-fast · ergo-1.0
    3   ████████                                          glm-5.3 · kimi-k3 · kimi-k3.1-pro
                                                          minimax-m4 · step-5
    4   ██                                                glm-5.4
    6   ███                                               muse-spark-1.3
    8   ████                                              gemini-4-hydrogen
   10   █████                                             gpt-6.2-sol · gemini-4-carbon
                                                          claude-sonnet-5-5
   12   ██                                                gemini-4-neon
   15   ██████                                            claude-opus-5-5 · muse-wonder
                                                          qwen-3.8-max-prime
   20   ████                                              claude-fable-5-2
   40   ████████                                          gpt-6.2-astra
  ─────────────────────────────────────────────────────────────────────────
       0        10        20        30        40 theos
```

### Chart: context window

```
  Context window, by model
  ─────────────────────────────────────────────────────────────────────────
  muse-ember        ████████████████████████████████████████████  1.0M  ← 1,048,576
  everything else   ███████████████                               320k  ← 27 models
  glyph-cluster     ████████████                                  256k
  claude-haiku-5-5  ████                                           95k
  ─────────────────────────────────────────────────────────────────────────
                   0      250k      500k      750k      1.0M
```

### Chart: the free tier's shape

```
  free models by context window
  ─────────────────────────────────────────────────────────────────────────
  1.0M  ▏█▏                                    muse-ember
  320k  ▏█████████▏                            glm-5.3-flash · deepseek-v4.1-flash
                                               qwen-3.8-flash · minimax-m3.1-flash
                                               gpt-6-luna · mimo-2.6-flash
                                               inkling-2-mini · deepai-cyber
  256k  ▏███████▏                              glyph-cluster
   95k  ▏██▏                                   claude-haiku-5-5
  ─────────────────────────────────────────────────────────────────────────
        0    2    4    6    8   10  models
```

### Which model should I pick?

```
                  ┌──────────────────────────────┐
                  │   what are you doing?        │
                  └───────────────┬──────────────┘
                                  │
          ┌───────────────────────────────────────────────┐
          │                       │                       │
          ▼                       ▼                       ▼
┌───────────────────┐   ┌───────────────────┐   ┌───────────────────┐
│  agentic work     │   │  huge context     │   │  quick Q&A        │
│  tools, edits     │   │  whole repo       │   │  chat             │
└─────────┬─────────┘   └─────────┬─────────┘   └─────────┬─────────┘
          │                       │                       │
          ▼                       ▼                       ▼
    glm-5.3-flash
     free · 320k
  best native-tool
     reliability
                             muse-ember
                             free · 1.0M
                             the only 1M
                             free model
                                                  claude-haiku-5-5
                                                     free · 95k
                                                       fastest
          │                       │                       │
          ┴───────────────────────┴───────────────────────┴
                                  │
                                  ▼
                 ┌────────────────────────────────┐
                 │  need more horsepower?         │
                 │  /model -> claude-sonnet-5-5   │
                 │            (10 theos)          │
                 │  /model -> claude-opus-5-5     │
                 │            (15 theos)          │
                 └────────────────────────────────┘
```

### Get a key

There is **no signup page**. The key is the one the **DeepAI Code app** saves
after you sign in once:

```
  ~/.deepai-code/userdata/secrets/deepai-account.bin
  └── JSON with an "apiKey" field
```

`zim-claude` reads it directly, so if the app is installed and signed in,
**there is nothing to configure** — just run `zim-claude`.

If you want to supply it yourself:

| Method | How | Cached? |
|---|---|---|
| 1 | paste it at the first prompt | ✅ `~/.local/share/zim-claude/deepai.key` (mode 600) |
| 2 | `export DEEPAI_API_KEY=…` in your shell profile | ❌ never written to disk |
| 3 | `export ZIM_CLAUDE_API_KEY=…` | ❌ never written to disk |

The key is asked for **once**. After that every run reads the cached copy.

---

## 0x04 — Anatomy of a run

Seven steps, in order. Each one exists because of a specific thing DeepAI does
differently from Anthropic, and each is worth knowing when something goes wrong.

```
  ┌───────────────────────────────────────────────────────────────────────┐
  │  1. resolve the key                                                   │
  │     env → state dir → DeepAI Code app's saved secret → prompt         │
  ├───────────────────────────────────────────────────────────────────────┤
  │  2. probe it with a real inference call                               │
  │     POST /deepai_code/chat/completions   max_tokens: 1                │
  ├───────────────────────────────────────────────────────────────────────┤
  │  3. fetch the catalogue                                               │
  │     GET /deepai_code/models   (key-gated)                             │
  ├───────────────────────────────────────────────────────────────────────┤
  │  4. pick a model                                                      │
  │     free first, then by Theos cost, then by id                        │
  ├───────────────────────────────────────────────────────────────────────┤
  │  5. write the modelPicker settings file                               │
  │     so /model lists all 32 models                                     │
  ├───────────────────────────────────────────────────────────────────────┤
  │  6. start the translation proxy on a free loopback port               │
  │     health-check it, pass --parent-pid                                │
  ├───────────────────────────────────────────────────────────────────────┤
  │  7. export ANTHROPIC_*, run claude, stop the proxy                    │
  │     process-scoped only; nothing written to your shell profile        │
  └───────────────────────────────────────────────────────────────────────┘
```

**① The API root is `https://api.deepai.org`.**

Chat lives at `/deepai_code/chat/completions`. There is **no** Anthropic
Messages route. That is why the wrapper starts the translation proxy rather
than exporting the upstream URL directly.

**② The key is validated with a real inference call, not a metadata route.**

The catalogue route answers **`426 lane_version_unsupported`** without the lane
header, and `401 auth_required` with a bad key — so neither is a clean probe.
The wrapper sends one real request: `max_tokens: 1`, on the default free model,
and reads the status.

That also makes the failure modes precise:

| Status | Meaning | What the wrapper says |
|---|---|---|
| `200` | key works | proceeds |
| `401` / `403` | key is bad | names the app, re-asks up to 3 times if typed |
| `402` | **key is fine, account is out of Theos** | says so — rotating the key would be the wrong fix |
| `426` | lane header stale | says so — update zim-claude |
| `429` | rate-limited | says so |
| `000` | unreachable | names the host |

**③ The catalogue is fetched from the bare host, with the key.**

`GET https://api.deepai.org/deepai_code/models` is **key-gated** — it is not
public, and it is not under `/v1`, which is why the wrapper carries a separate
`ZIM_CLAUDE_CATALOG_URL`. The response is a `{"models": [...]}` object, and each
entry carries its own `theosPerRequest`, `contextWindow`, `maxTokens` and `input`
modalities.

A catalogue failure is **not fatal**: the key has already been proven to work,
so the wrapper warns and falls back to the default model rather than refusing to
start.

**④ A model is chosen, and the choice is remembered.**

The picker shows the model id, display name, tier/Theos cost and context length,
and defaults to last session's model when the catalogue still lists it. A fresh
install starts on `deepai/glm-5.3-flash`. `ZIM_CLAUDE_MODEL` skips the picker
entirely, which is what a script wants. A one-item catalogue is taken directly
rather than shown as a menu.

```
    ┌────────────────────────────────────────────────────────────────────┐
    │                                                                    │
    │   $ zim-claude                                                     │
    │                                                                    │
    │   ▸ 32 text models on api.deepai.org — 11 free                     │
    │                                                                    │
    │     1) deepai/claude-haiku-5-5       Claude Haiku 5.5   free   95k │
    │     2) deepai/deepai-cyber           DeepAI Cyber       free  320k │
    │     3) deepai/deepseek-v4.1-flash    DeepSeek V4.1 …    free  320k │
    │     4) deepai/glm-5.3-flash          GLM 5.3 Flash      free  320k │
    │     …                                                              │
    │    32) deepai/gpt-6.2-astra          GPT-6.2 Astra      40 theos   │
    │                                                                    │
    │   select 1-32 [4]: █                                               │
    │                                                                    │
    └────────────────────────────────────────────────────────────────────┘
```

**⑤ A session settings file puts every model in `/model`.**

Claude Code's built-in `/model` list knows nothing about DeepAI's ids. The
wrapper writes a `modelPicker` file and passes it with `--settings`, so `/model`
lists **every text model in the catalogue** under its real name, for that
session only.

**⑥ The local proxy starts on a free loopback port.**

It is [`scripts/zim-claude-deepai-proxy`](scripts/zim-claude-deepai-proxy), a
stdlib-only Python program. It translates system prompts, user/assistant turns,
`tool_use` / `tool_result` blocks, tool schemas, `tool_choice`, images,
`max_tokens`, sampling parameters and streaming SSE. The wrapper reads the port
from a private file, health-checks it, and passes `--parent-pid` so the proxy
exits if the wrapper is killed.

**⑦ `claude` runs with `ANTHROPIC_*` scoped to that process, then the proxy stops.**

Nothing is written to your shell profile, and nothing is exported globally. When
`claude` exits its status is passed through unchanged, the proxy is stopped and
the port file is removed.

---

## 0x05 — The context window trap

This is the least obvious part of the integration, and getting it wrong is
**silent until a long session dies**.

Claude Code ships a catalog of the models it knows. Every DeepAI id — including
`deepai/claude-sonnet-5-5`, which is *not* the id Claude Code knows — is **not in
that catalog**. For an unknown model Claude Code does not refuse to run; it
guesses, and its guess is a **1M-token window**. Some DeepAI models are **95k**.

```
  ┌────────────────────────┐            ┌────────────────────────┐
  │ Claude Code assumes    │            │ the model really has   │
  │ 1,000,000 tokens       │            │ 95,000 tokens          │
  └────────────┬───────────┘            └────────────┬───────────┘
               │ auto-compact waits for 1M           │
               │ before it fires                     │
               ▼                                     ▼
  ┌────────────────────────────────────────────────────────┐
  │ the request hits the real limit first                  │
  │ -> 400 on length                                       │
  │ -> the session dies instead of compacting              │
  └────────────────────────────────────────────────────────┘
```

On top of that, every run printed a warning:

```
Claude Code doesn't recognize the model "deepai/glm-5.3-flash", so it assumes a
context window of 1m tokens.
```

Two separate settings fix the two separate halves of this, and **neither one
alone is enough**:

| Setting | What it fixes | What it does not |
|---|---|---|
| `behavesAs` on the `modelPicker` row | the warning, and the client-side handling (prompt profile, capability and effort defaults) | the window — it inherits the borrowed model's 200k |
| `CLAUDE_CODE_AUTO_COMPACT_WINDOW` | the window Claude Code actually plans against | the warning |

So the wrapper does **both**:

```
  ┌────────────────────────────────────────────────────────────────────────┐
  │  every modelPicker row gets:                                           │
  │      "behavesAs": "claude-sonnet-4-5"                                  │
  │      └── a stable id, the closest match for a general tool-calling     │
  │          model; this silences the warning and sets the client-side     │
  │          prompt profile, capability and effort defaults                │
  │                                                                        │
  │  and the session gets:                                                 │
  │      CLAUDE_CODE_AUTO_COMPACT_WINDOW = <catalogue contextWindow>       │
  │      └── the model's OWN number, not a hardcoded constant              │
  │          -> if DeepAI changes a window, the wrapper follows it         │
  │          -> clamped to 1,000,000 (Claude Code's ceiling)               │
  └────────────────────────────────────────────────────────────────────────┘
```

Claude Code caps the value it accepts at 1,000,000 and warns above it, so the
wrapper clamps a larger catalogue figure (Muse Ember advertises 1,048,576) to
1M. Only the last 48k of that model goes unused, and the session stays quiet.

> **`CLAUDE_CODE_MAX_CONTEXT_TOKENS` is *not* the lever here**, though it looks
> like one. It silences the prose but leaves the 1M assumption in place and still
> emits the `[claude-code:unrecognized_model]` telemetry line.

The result is a session that is quiet and correctly bounded:

```
$ zim-claude -p "/context"
## Context Usage
**Model:** deepai/glm-5.3-flash
**Tokens:** 20.5k / 320k (6%)
```

### The default model

A fresh install starts on **GLM 5.3 Flash** (`deepai/glm-5.3-flash`) — free,
320k context, and the model that followed the native tool protocol most reliably
in testing. For heavier agentic work, `/model` to `deepai/claude-sonnet-5-5` or
`deepai/claude-opus-5-5`, which spend Theos per call.

### Switching models with `/model`

`/model` inside Claude Code lists Claude Code's built-in lineup, which knows
nothing about DeepAI's ids. `zim-claude` fixes that by writing a `modelPicker`
settings file and passing it with `--settings`:

```
/model
  → Claude Haiku 5.5, DeepAI Cyber, DeepSeek V4.1 Flash 1017, GLM 5.3 Flash,
    Glyph Cluster, GPT-6 Luna, Inkling 2 Mini, MiMo 2.6 Flash, MiniMax M3.1 Flash,
    Muse Ember 1.1, Qwen 3.8 Flash, MiMo 2.6 Pro, … GPT-6.2 Astra
```

Four details worth knowing:

| Detail | Behaviour |
|---|---|
| **Nothing is written to `~/.claude/settings.json`** | these models only exist while routed through DeepAI, so a plain `claude` in another terminal must not inherit them. The file lives at `~/.local/share/zim-claude/claude-settings.json` |
| **Your own `--settings` wins** | if you pass one, the wrapper steps aside and says so |
| **`ZIM_CLAUDE_NO_PICKER=1`** | turns the whole thing off — including on a machine that has already run once and left a settings file behind |
| **The proxy honours the id** | a `/model` pick containing `/` (every DeepAI id) is sent upstream with the prefix stripped; Anthropic tier names are mapped to the session's model |

Claude Code's own gateway discovery (`CLAUDE_CODE_ENABLE_GATEWAY_MODEL_DISCOVERY=1`)
is **not** used, deliberately: it keeps only ids containing `claude` or
`anthropic`, which would hide every non-Claude model — most of the catalogue.

### Keys from other providers are refused

A key from a provider this package no longer routes to cannot work, and sending
it to DeepAI would read as "your key is broken". The wrapper names the real
reason instead:

| Situation | What happens |
|---|---|
| `ZIM_CLAUDE_API_KEY` holds a `ctai_…` key | refused — CanTrust is no longer a route |
| `ZIM_CLAUDE_API_KEY` holds a `coa_…` key | refused — Coarena is no longer a route |
| `ZIM_CLAUDE_API_KEY` holds a `tj_…` key | refused — Token Juice is not a route |
| `ZIM_CLAUDE_API_KEY` holds a `thk_…` key | refused — TokenHarbor is not a route |
| `ZIM_CLAUDE_API_KEY` holds an `sk-ant-…` key | refused — that is an Anthropic key |
| `ZIM_CLAUDE_BASE_URL` names any of them | refused, with the reason |
| No key anywhere, terminal available | prompts once, then caches it |
| No key anywhere, no terminal | exits 2 and names `DEEPAI_API_KEY` |

The old shared Token Juice key still sits in `config/token`, kept as a marker so
nobody goes looking for it — but **nothing loads it any more**: not the
installer, not the wrapper, not the Windows port. `tests/run-tests.sh` fails if a
loader comes back.

### The LiteLLM proxy is optional and unrelated

`install.sh` still installs the LiteLLM proxy and its `~/tokenjuice/` config,
because other harnesses on the machine may use it. `zim-claude` itself does not
touch it: the DeepAI route goes through the bundled Python proxy, and the
wrapper never reads `~/tokenjuice/`.

---

## 0x06 — Install

<table>
<tr><th align="left">Linux · macOS · WSL</th><th align="right">Windows</th></tr>
<tr><td>

<pre><code>git clone &lt;this repo&gt; zim-claude
cd zim-claude
./install.sh</code></pre>

</td><td>

<pre><code>git clone &lt;this repo&gt; zim-claude
cd zim-claude\windows
win-install.bat</code></pre>

</td></tr>
</table>

That's it. Open a new terminal and run `zim-claude`.

The installer does **not** ask for a DeepAI key — it installs the command and the
translation proxy, records the checkout for auto-update, and leaves
`~/tokenjuice/` exactly as it found it. Run `zim-claude` and it asks for a key
once, then caches it (see [0x03](#0x03--the-catalogue)).

If you want the optional LiteLLM proxy route for another harness on the machine,
pass a key in:

```bash
ZIM_CLAUDE_TOKEN=tj_… ./install.sh
```

### Which installer do I run?

| Installer | Platform | What it sets up | Run it with |
|---|---|---|---|
| `install.sh` | Linux · macOS · WSL | the `zim-claude` command (DeepAI) + the optional CLI proxy | `./install.sh` |
| `windows\win-install.bat` | Windows | `zim-claude` (DeepAI), plus the optional CLI proxy *and* the `:4002` desktop gateway | `win-install.bat` |
| `claude-desktop-integration/install.sh` | Linux · macOS | the `:4002` gateway only (Token Juice, not DeepAI) | `cd claude-desktop-integration && ./install.sh` |

You normally only need the first one for your platform. The third exists for
people who want the Claude Desktop gateway without the CLI side.

> **On Windows, `win-install.bat` is the entry point** — it forwards every flag
> to `win-install.ps1`, which holds the logic. It is a `.bat` so it can be
> double-clicked and so it still runs when the machine's execution policy would
> refuse a bare `.ps1`.

### Requirements

`zim-claude` needs `claude`, `bash`, `curl`, `base64` and **Python 3.8+**. The
optional LiteLLM proxy needs `litellm` on top. The installer checks for each and
offers to install anything missing. **Nothing is installed without you answering
`y`.**

| Tool | If missing |
|---|---|
| `bash`, `curl`, `base64` | required — the installer reports and exits |
| `python3` 3.8+ | required for the DeepAI translation proxy — the installer reports the platform's install command |
| Claude Code (`claude`) | offers `curl -fsSL https://claude.ai/install.sh \| bash` |
| `litellm` | offers to build a private virtualenv containing it |

**Python is part of the DeepAI route, not an optional extra.** Claude Code itself
does not need Python; the translation proxy does. On a machine without Python the
CLI cannot complete a turn, so the installer treats a missing `python3` as a
failed prerequisite rather than a note. Windows requires Python 3.10+ (the
installer offers `winget install Python.Python.3.12`).

**You do not need litellm, pip, or a writable system Python.** If no `litellm` is
found, the installer creates a virtualenv at `~/.local/share/zim-claude/venv` and
installs `litellm[proxy]` and `uvloop` into it. Nothing is activated by hand and
no `--break-system-packages` is involved. If you already have a `litellm` on
`PATH` or in `~/.local/bin`, it is reused and no venv is built.

Claude Code uses Anthropic's official installer rather than `npm install -g`: no
Node dependency, and it sets up the launcher and shell integration itself. It is
run **without sudo** — it installs under `$HOME` and exits with an explicit error
if it detects sudo, so running it under sudo would guarantee failure.

<details>
<summary><b>If <code>python3</code> has no <code>pip</code> or no <code>venv</code></b></summary>

Neither is needed for the DeepAI proxy: it is stdlib-only, so the interpreter
alone is enough. The LiteLLM proxy still needs a venv, and `python3 -m venv`
bootstraps its own `pip` from `ensurepip`, so a Python with no system pip still
builds it — this is the default on Arch, where `python` ships without pip. The
old advice here (`python3 -m pip install ...`) failed with `No module named pip`
and installed nothing; the venv path avoids that entirely.

`venv` itself is the one thing that must be present for the LiteLLM proxy.
Debian/Ubuntu split it out of the interpreter package, and the installer detects
that and names the fix:

| Platform | If `python3 -m venv` is missing |
|---|---|
| Debian/Ubuntu | `sudo apt install python3-venv` |

`pipx install 'litellm[proxy]'` also works if you prefer it — `start-litellm.sh`
uses whatever litellm it finds first, so a pipx install is picked up and no venv
is built.

</details>

<details>
<summary><b><code>zim-claude: command not found</code> right after installing</b></summary>

The installer is a subprocess and cannot change the `PATH` of the shell that
launched it. A new terminal picks up `~/.local/bin` automatically; to fix the
shell you are already in:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

(`hash -r` will not help — it clears bash's command-lookup cache and never adds a
directory to `PATH`.)

</details>

### What it puts where

| Path | Purpose |
|---|---|
| `~/.local/bin/zim-claude` | the command |
| `~/.local/bin/zim-claude-deepai-proxy` | the per-session Anthropic ↔ OpenAI translation proxy, with native tools |
| `~/.local/bin/zim-claude-update.sh` | background self-updater (also runnable by hand) |
| `~/.local/bin/start-litellm.sh` | optional proxy manager: `start`/`stop`/`restart`/`status`/`logs` |
| `~/tokenjuice/source` | the optional LiteLLM proxy's env profile — Token Juice key + base URL + model (mode 600); only written when you pass `ZIM_CLAUDE_TOKEN` |
| `~/tokenjuice/litellm-config.yaml` | LiteLLM proxy config: which model name maps to which upstream |
| `~/.local/share/zim-claude/venv/` | the optional proxy's private virtualenv (litellm + uvloop) |
| `~/.local/share/zim-claude/deepai.key` | your DeepAI key, cached after the first prompt (mode 600) |
| `~/.local/share/zim-claude/claude-settings.json` | the `modelPicker` file that puts the whole catalogue in `/model` (mode 600) |
| `~/.local/share/zim-claude/last-model` | the model you picked last time — the picker's default |
| `~/.local/share/zim-claude/deepai-proxy.log` | what the translation proxy said (rotated at 256 KB) |
| `~/.local/share/zim-claude/update.conf` | which checkout and branch the updater tracks |
| `~/.local/share/zim-claude/update.log` | what the updater did, last few hundred KB |
| `~/.local/share/zim-claude/` | install state + backups (mode 700) |

Anything it would overwrite is backed up first, under
`~/.local/share/zim-claude/backups/<timestamp>/`.

### Where the optional proxy configuration lives

Both the credential and the model names for the **optional LiteLLM route** live in
one directory outside the repo — `~/tokenjuice/`, which other harnesses on the
machine share. **`zim-claude` does not read any of it**: it is kept for the other
harnesses and for a Token Juice key of your own.

| File | What is in it | Who owns it |
|---|---|---|
| `~/tokenjuice/source` | `ANTHROPIC_AUTH_TOKEN` (the `tj_…` key), `ANTHROPIC_BASE_URL`, `ANTHROPIC_MODEL` — mode 600 | you; `install.sh` creates it only when it is missing |
| `~/tokenjuice/litellm-config.yaml` | the CLI route: model alias → Token Juice upstream id | you; `install.sh` copies the template in only when it is missing |
| `~/tokenjuice/litellm-config.desktop.yaml` | the `:4002` route for Claude Desktop, under a `claude-*` alias | you; `claude-desktop-integration/install.sh` copies it in only when it is missing |

Change the model by editing the `model_name` in `litellm-config.yaml` and the
`ANTHROPIC_MODEL` in `source`, then `start-litellm.sh restart`. The upstream id in
Token Juice carries a rotating snapshot suffix, so re-read
`https://api.tokenjuice.ai/v1/models` before picking a new one — a stale suffix
fails as a bare `404 Model not found`.

Nothing in this repo overwrites those three files, `--force` included. `config/`
and `claude-desktop-integration/` hold the templates used for a first install, and
`ZIM_CLAUDE_TOKENJUICE_DIR` moves the whole directory if you want it somewhere
else.

### Installer flags

```
./install.sh                install
./install.sh --dry-run      print every action, change nothing
./install.sh --uninstall    remove what the installer created
./install.sh --force        overwrite files you have hand-edited (still backs up)
./install.sh --no-rc        don't touch ~/.bashrc
./install.sh --start        start the LiteLLM proxy when done
./install.sh --no-venv      never build the proxy virtualenv
./install.sh --port N       use port N instead of auto-detecting one
```

Re-running `install.sh` is safe and idempotent — it compares file contents and
skips anything already up to date, and a venv that already holds litellm is left
alone.

Building the venv downloads a few hundred megabytes, so it is **asked about, never
assumed**. In a non-interactive run (`curl … | bash`, CI) there is no terminal to
ask, so it is skipped and the installer says so — the CLI half still installs.
Re-run `./install.sh` from a terminal to build it, or use `--no-venv` to skip the
question.

`--uninstall` removes the files it installed, but **only if you haven't edited
them**, and never touches `~/tokenjuice/` — neither the profile nor the model
config. It removes the proxy virtualenv too — but only one this installer built; a
venv you made yourself is left in place. Your cached DeepAI key and `/model`
settings are yours and stay put.

**The credential never comes from the repo.** `~/tokenjuice/` is shared with other
harnesses on the machine, so an existing profile and an existing model config are
used as they are and never rewritten, `--force` included. If the profile already
holds a key, it is kept — with a warning when it does not look like a Token Juice
key (`tj_…`), because Token Juice will reject a key issued elsewhere. If there is
no profile at all, the installer uses `ZIM_CLAUDE_TOKEN` when it is set and
otherwise skips the profile entirely — a missing key is not an error, and nothing
is read from `config/token`.

It also repairs a profile that points at a port which **rejects its own token**.
That happens when another LiteLLM — ZimZilla's, a leftover install — already owns
the port and answers every request with `No connected db.` The token is fine, the
port is not, so the installer backs the profile up and moves only
`ANTHROPIC_BASE_URL`.

### Which port it picks

The installer probes the local ports and writes the one that works into the
profile:

| Found | Result |
|---|---|
| The profile's port already accepts the token | keep it |
| The profile's port is free | keep it — the optional proxy can start there |
| The profile's port is held by a proxy that rejects the token | move to a port that accepts it |
| No proxy accepts the token anywhere | take the first free port |

The default is `4000`. Candidates are tried in the order `4000`, `4001`, then
`4003`–`4010` (`4002` is the Claude Desktop gateway). Override the whole search
with `--port N`.

The proxy manager follows the profile's port, so a profile moved to `:4005` works
with no environment variable set. `LITELLM_PORT` still wins when you set it
explicitly.

### The shell config

An `ANTHROPIC_AUTH_TOKEN` in `~/.bashrc` that points at the local LiteLLM proxy
but is not the profile's key is a dead provider for plain `claude`. The installer
backs the file up and rewrites those four `ANTHROPIC_*` lines to the profile's
key, the auto-detected port, and the model named in
`~/tokenjuice/litellm-config.yaml`. Everything else in the file — your aliases,
your own exports, the `PATH` block — is untouched.

A profile aimed at another provider is reported, never changed. `--no-rc` skips
this migration along with the `PATH` block.

### Auto-update

`zim-claude` keeps itself current. Each time it starts, it launches
`zim-claude-update.sh` **in the background** and then hands off to `claude`
immediately — the updater can never delay, block or fail a session. It costs a
fork, and the health check is unaffected.

The updater is deliberately conservative:

| Rule | Why |
|---|---|
| At most once an hour | a fetch on every invocation would be noise |
| Locked | two sessions starting at once cannot update together |
| Clean checkout only | a dirty tree is reported and skipped, never stashed |
| Fast-forward only | never `reset`, `force` or merge; a diverged branch is left alone |
| `--no-venv --no-rc` | no surprise downloads, no rewriting your shell config |
| Never restarts the proxy | a running session keeps its proxy and config |

It only works from a git checkout on a named branch — an unpacked tarball has
nothing to pull from, and the installer records `auto-update: disabled` in that
case. Point it at a different checkout by re-running `./install.sh` from that
checkout.

```bash
zim-claude-update.sh          # update now, ignoring the interval
```

Configure or disable it with environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `ZIM_CLAUDE_NO_UPDATE` | `0` | set to `1` to never auto-update |
| `ZIM_CLAUDE_UPDATE_INTERVAL` | `3600` | seconds between checks (`0` = every run) |
| `ZIM_CLAUDE_UPDATE_FORCE` | `0` | set to `1` to ignore the interval |
| `ZIM_CLAUDE_UPDATE_TIMEOUT` | `20` | seconds allowed for `git fetch` |

The log is at `~/.local/share/zim-claude/update.log` (rotated at 256 KB). Every
outcome — updated, already current, dirty, diverged, fetch failed — is a line
there.

---

## 0x07 — Windows

Windows gets its own installer under `windows/`. It is **native** — no WSL, no Git
Bash, no Node, and no Administrator rights.

`zim-claude` routes to DeepAI here too. The same Python translation proxy is
installed beside the wrapper (`zim-claude-deepai-proxy`), so **Python 3.10+ is
required** for the CLI. The optional LiteLLM proxies below are separate; one
installer sets up **both** of them because on Windows they are usually wanted
together:

| | CLI (DeepAI) | Optional LiteLLM proxies |
|---|---|---|
| Route | `claude` → local Python proxy → `api.deepai.org` | `:4000` CLI, `:4002` Claude Desktop |
| Config | `%USERPROFILE%\.local\share\zim-claude\` | `%USERPROFILE%\tokenjuice\litellm-config*.yaml` |
| Credential | `%USERPROFILE%\.local\share\zim-claude\deepai.key` | `%USERPROFILE%\tokenjuice\source` |
| Log | `...\deepai-proxy.log` | `...\logs\cli.log`, `...\logs\desktop.log` |

It installs the same `zim-claude` command you get on Linux, into
`%USERPROFILE%\.local\bin`:

```bat
zim-claude                                  :: interactive session
zim-claude --dangerously-skip-permissions   :: any claude flag works
zim-claude -p "explain this function"       :: non-interactive
zim-claude mcp list                         :: any claude subcommand works
```

The command works identically from `cmd.exe` and from PowerShell. Every argument
is forwarded to `claude.exe` untouched, and its exit code passes through — so
`zim-claude -p "x" && next-step` behaves the way you'd expect.

### Windows flags

```
win-install.bat                 install both sides, start the optional proxies
win-install.bat -DryRun         print every action, change nothing
win-install.bat -SkipDesktop    CLI only
win-install.bat -SkipCli        Claude Desktop gateway (:4002) only
win-install.bat -NoStart        install but don't start the optional proxies
win-install.bat -Force          overwrite hand-edited files (backed up first)
win-install.bat -Port N         use port N instead of auto-detecting one
win-install.bat -Uninstall      remove what the installer created
```

Start with `-DryRun` to review every action before anything changes.

Same guarantees as the Linux installer: it backs up anything it would overwrite,
compares contents so a re-run is a no-op, and **never overwrites your env
profile** — that file holds a live credential, so `-Force` does not apply to it.

### Manage the optional proxies

`start-proxies` drives both:

```powershell
start-proxies start                 # bring both up
start-proxies status                # is it running?
start-proxies status -Which desktop # just the :4002 gateway
start-proxies gateway               # print the values for the Desktop UI
start-proxies logs                  # tail both logs
start-proxies restart
start-proxies stop
```

Run the command, not the `.ps1` by name. A `.ps1` cannot be executed by name alone
(`.\start-proxies.ps1` is required, and on a Windows client the default
`Restricted` execution policy blocks it anyway). `start-proxies.cmd` is what makes
the plain command work: it passes `-ExecutionPolicy Bypass` for that one
invocation, so your machine's policy is untouched. Every `.ps1` here has such a
shim for the same reason.

You normally never need these: on Windows too, `zim-claude` itself talks to DeepAI
and never starts or health-checks these proxies. They are the optional LiteLLM
route.

Windows gets the same auto-update as Linux: `zim-claude` starts
`zim-claude-update.ps1` in a hidden background process and hands off immediately.
It reads `%USERPROFILE%\.local\share\zim-claude\update.json`, writes its log to
`...\update.log`, and runs `win-install.bat -NoStart` after a fast-forward. Run
`zim-claude-update` (the `.cmd` shim) to update by hand, or set
`ZIM_CLAUDE_NO_UPDATE=1` to disable it.

### Windows requirements

| Tool | If missing |
|---|---|
| Python 3.10+ | required for the DeepAI translation proxy; offers `winget install Python.Python.3.12` |
| `litellm` | offers `python -m pip install --user "litellm[proxy]"` (optional route only) |
| Claude Code | offers Anthropic's native installer, `irm https://claude.ai/install.ps1 \| iex` |

Claude Code on Windows needs **no** WSL, Node, or Administrator rights. It
installs to `%USERPROFILE%\.local\bin\claude.exe`.
[Git for Windows](https://git-scm.com/downloads/win) is optional — Claude Code
only needs it for its Bash tool.

`install.sh` at the repo root remains the Linux/macOS/WSL installer and is
unchanged.

---

## 0x08 — Claude Desktop — the `zim` gateway

> **This is the optional Token Juice route, not the DeepAI CLI route.** It is
> separate from `zim-claude`: its own port, config, log and PID file. The CLI
> proxy steers **Claude Code**; Claude Desktop is a different app and ignores
> those environment variables.

The **zim gateway** provides a free Claude Opus tier to Claude Desktop through
LiteLLM. When it spawns its embedded agent Claude Desktop *blanks* the
`ANTHROPIC_*` variables and injects its own credentials. It only accepts a custom
endpoint through **Third-Party Inference → Gateway**.

So there is a second, independent proxy on `:4002` for it. Separate port, config,
log and PID file — the CLI proxy keeps working untouched.

<div align="center">

<table>
<tr>
<td align="center" valign="top" width="50%">
<img src="screenshots/screenshot-1-claude-desktop.png" alt="Claude Desktop showing a gateway model" width="440"><br>
</td>
</tr>
</table>

</div>

### Set it up

```bash
cd claude-desktop-integration
./install.sh
```

Then in Claude Desktop: **Settings → Developer → Third-Party Inference → Gateway**,
and enter the values `verify.sh` prints.

### Desktop gateway configuration

| Setting | Value |
|---|---|
| Gateway URL | `http://127.0.0.1:4002` |
| Gateway API key | `sk-claude-desktop-local` (or your `CLAUDE_DESKTOP_LITELLM_KEY`) |
| Model | a `claude-*` id from `/v1/models` |

### The LiteLLM proxy (optional)

`start-litellm.sh` manages the optional LiteLLM route:

```bash
start-litellm.sh start
start-litellm.sh status
start-litellm.sh logs
start-litellm.sh restart
start-litellm.sh stop
```

It reads `~/tokenjuice/source` itself. `zim-claude` never does.

---

## 0x09 — Configuration

`zim-claude` takes **no flags of its own** — every argument goes to `claude`.
Configure it through environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `ZIM_CLAUDE_API_KEY` | (unset) | your DeepAI key; skips the prompt and is never cached (`DEEPAI_API_KEY` works too) |
| `ZIM_CLAUDE_MODEL` | `deepai/glm-5.3-flash` | pin a model id to skip the picker |
| `ZIM_CLAUDE_BASE_URL` | `https://api.deepai.org` | the API root; naming an old provider is refused |
| `ZIM_CLAUDE_CATALOG_URL` | `https://api.deepai.org/deepai_code/models` | the key-gated catalogue; it is not under `/v1` |
| `ZIM_CLAUDE_BIN` | `claude` on `PATH` | which claude to run |
| `ZIM_CLAUDE_STATE_DIR` | `~/.local/share/zim-claude` | cached key, last pick and the settings file |
| `ZIM_CLAUDE_NO_PICKER` | `0` | set to `1` to leave `/model` alone (and stop passing `--settings`) |
| `ZIM_CLAUDE_NO_UPDATE` | `0` | set to `1` to never auto-update |
| `ZIM_CLAUDE_FREE_ONLY` | `0` | set to `1` to offer only free (`0` Theos) models |
| `ZIM_CLAUDE_PROXY_URL` | (unset) | use an existing translation proxy at this URL instead of starting the bundled one |
| `ZIM_CLAUDE_PROXY_BIN` | beside the wrapper | the translation proxy to run |
| `ZIM_CLAUDE_PYTHON` | `python3`/`python` | the interpreter for the proxy |

`zim-claude` also sets two variables for the `claude` process it starts, both
derived from the catalog rather than hardcoded: `CLAUDE_CODE_AUTO_COMPACT_WINDOW`
(the model's real `contextWindow`, clamped to Claude Code's 1M ceiling) and,
inside the settings file, `behavesAs` on each row. See
[0x05](#0x05--the-context-window-trap).

Scripted use — no prompts at all:

```bash
DEEPAI_API_KEY=… ZIM_CLAUDE_MODEL=deepai/glm-5.3-flash \
  zim-claude -p "explain this function"
```

With `ZIM_CLAUDE_FREE_ONLY=1`:

```bash
DEEPAI_API_KEY=… ZIM_CLAUDE_FREE_ONLY=1 zim-claude
```

<details>
<summary><b>Variables for the optional LiteLLM proxy</b></summary>

| Variable | Default | Meaning |
|---|---|---|
| `LITELLM_ENV_FILE` | `~/tokenjuice/source` | profile to source |
| `LITELLM_CONFIG` | `~/tokenjuice/litellm-config.yaml` | proxy config — the model names live here |
| `ZIM_CLAUDE_TOKENJUICE_DIR` | `~/tokenjuice` | where the profile and both configs live |
| `ZIM_CLAUDE_TOKEN` | (unset) | the `tj_…` key, for an unattended install |
| `LITELLM_PORT` | the profile's port | proxy port — set this to override the profile |
| `LITELLM_LOG` | `/tmp/litellm-proxy.log` | proxy log |
| `LITELLM_SERVICE` | `<install dir>/start-litellm.sh` | proxy manager |
| `LITELLM_BIN` | (auto-detected) | pin an exact litellm binary |
| `ZIM_CLAUDE_VENV` | `~/.local/share/zim-claude/venv` | where to look for the venv |

`start-litellm.sh` reads the profile itself; `zim-claude` never does.

</details>

---

## 0x0A — Troubleshooting

### The error-code map

```
  ┌──────────┬──────────────────────────────────────────────────────────────┐
  │  HTTP    │  what it actually means                                      │
  ├──────────┼──────────────────────────────────────────────────────────────┤
  │  200     │  key works                                                   │
  │  401/403 │  key is bad or revoked                                       │
  │  402     │  key is FINE - the account is out of Theos                   │
  │  426     │  lane header stale - update zim-claude                       │
  │  429     │  rate-limited                                                │
  │  000     │  unreachable - DNS, proxy, firewall                          │
  └──────────┴──────────────────────────────────────────────────────────────┘
```

| Symptom | Cause | Fix |
|---|---|---|
| **It asks for a DeepAI api_key.** | first-run prompt | sign in to the DeepAI Code app once, or paste the key it saved at `~/.deepai-code/userdata/secrets/deepai-account.bin`. Cached at `~/.local/share/zim-claude/deepai.key` (mode 600) — you are not asked again |
| **It exits 2 saying there is no terminal to ask on.** | prompts need a TTY | in a script, CI or a piped install, say what you want up front: `DEEPAI_API_KEY=… ZIM_CLAUDE_MODEL=deepai/glm-5.3-flash` |
| **`python3 is required for the DeepAI translation proxy.`** | DeepAI is OpenAI-compatible; Claude Code is Anthropic-only; the translation layer is Python | install Python 3.8+ (`sudo apt install python3`, `sudo pacman -S python`, `sudo dnf install python3`), or set `ZIM_CLAUDE_PYTHON` |
| **`that is a CanTrust key (ctai_…)` / `that is a Coarena key (coa_…)`** | `ZIM_CLAUDE_API_KEY` (or the cached key) holds a key from a provider this package no longer routes to | it cannot work on DeepAI, so it is refused rather than sent and reported as a bad key. Save a DeepAI key instead |
| **`DeepAI rejected ZIM_CLAUDE_API_KEY (HTTP 401)`** | key is wrong or revoked | sign in to the DeepAI Code app again to refresh it |
| **`this DeepAI key is valid but the account has no Theos left.`** | a 402 from DeepAI — the key is fine, the balance is not | top up in the DeepAI Code app, or choose a free model (`ZIM_CLAUDE_FREE_ONLY=1`) |
| **`DeepAI refused this client version (HTTP 426).`** | the lane header is stale | update zim-claude (`zim-claude-update.sh`) |
| **`DeepAI does not serve that model id.`** | a 400 `model_not_found` | the catalogue moves; pick another model from the picker |
| **The translation proxy did not start.** | missing/too-old Python, missing proxy file after an upgrade, or a port problem | the wrapper prints the tail of `~/.local/share/zim-claude/deepai-proxy.log`. Run the proxy by hand to see its stderr (below) |
| **`/model` does not list the DeepAI models.** | you passed your own `--settings`, or `ZIM_CLAUDE_NO_PICKER=1` is set | check `~/.local/share/zim-claude/claude-settings.json` exists and is valid JSON |
| **It prints `Claude Code doesn't recognize the model "…"`.** | a `behavesAs` row did not reach Claude Code — usually because you passed your own `--settings`, which replaces the wrapper's file wholesale | the session still works, but Claude Code is assuming a 1M-token window instead of the model's real one, so a long session will 400 on length before auto-compact fires. Either drop your `--settings` or add `behavesAs` to your own `modelPicker` rows |
| **A long session dies with a length error instead of compacting.** | same cause: the window Claude Code planned against was too large | check that `CLAUDE_CODE_AUTO_COMPACT_WINDOW` is set in the session (`/context` shows the window it is using) and that the catalog still advertises a `contextWindow` for the model |
| **It warns `ignoring inherited ANTHROPIC_BASE_URL=...`.** | your shell exports an `ANTHROPIC_BASE_URL` — often the old `~/tokenjuice/source` profile, a LiteLLM proxy, or CanTrust | `zim-claude` replaces it for its own process only, so plain `claude` is unaffected. The warning is informational; drop the export to silence it |
| **The optional LiteLLM proxy won't start.** | port already held by a stray process, or a required env var unset | `start-litellm.sh logs`. `start-litellm.sh` verifies that every `os.environ/<VAR>` referenced by the config is actually set before launching |
| **`zim-claude -p "x"` output won't pipe into `jq`.** | — | all of `zim-claude`'s own diagnostics go to stderr, so stdout stays clean: `zim-claude -p "hi" --output-format json 2>/dev/null \| jq .` |

Run the proxy by hand to see its stderr:

```bash
python3 ~/.local/bin/zim-claude-deepai-proxy --port 0 --upstream https://api.deepai.org
```

### Windows-specific

| Symptom | Cause | Fix |
|---|---|---|
| **`... is not digitally signed. You cannot run this script on the current system.`** | Windows is refusing the script on execution policy | run the `.cmd`/`.bat` next to it instead of the `.ps1` by name — `win-install.bat`, `start-proxies.cmd`, `verify.cmd`, `zim-claude.cmd`. Each passes `-ExecutionPolicy Bypass` for its own invocation only, so your machine's policy is never changed. Invoking `.\some-script.ps1` directly skips that bypass |
| **A `.cmd` shim is *also* refused.** | the policy is set by **Group Policy**, which overrides the command-line bypass | PowerShell's own documentation is explicit that the session policy "doesn't take precedence over the execution policy set by using a Group Policy." Check with `Get-ExecutionPolicy -List` — a non-`Undefined` value in `MachinePolicy` or `UserPolicy` means Group Policy owns it and only an administrator can change it |
| **Files from a downloaded ZIP are refused even though unsigned.** | mark-of-the-web | `Unblock-File .\script.ps1`. A `git clone` never sets it in the first place |
| **`win-install.bat` dies with `Missing closing '}'` or `Unexpected token`.** | Windows PowerShell 5.1 reads a BOM-less `.ps1` using the machine's ANSI codepage, not UTF-8. A character like an em dash is three UTF-8 bytes, and `0x94` decodes to a curly quote that PowerShell accepts as a string terminator — so one character inside a string ends it early, desynchronises every quote after it, and the parser reports a brace error hundreds of lines from the real cause. `cmd.exe` misreads its own files the same way | everything under `windows/` is kept pure ASCII, which `tests/run-tests.sh` enforces |

### Desktop-specific

| Symptom | Cause | Fix |
|---|---|---|
| **Desktop picker is empty / model missing.** | a non-claude name is silently dropped by the app | confirm `verify.sh` shows a `claude*` id from `/v1/models`. This is the Token Juice gateway, not the DeepAI CLI |
| **Desktop requests fail with 400.** | the upstream rejected Anthropic-only fields | ensure `drop_params: true` is on the model entry (it is by default here) |
| **`{"error":{"message":"No connected db.","type":"no_db_connection"}}`** | the gateway key did not match `master_key` | make sure the app's *Gateway API key* is exactly `sk-claude-desktop-local` (or whatever `CLAUDE_DESKTOP_LITELLM_KEY` you set). With no matching key LiteLLM treats it as a DB-backed virtual key and there is no DB, hence the odd message |

---

## 0x0B — Notes for maintainers

**The translation proxy is load-bearing, not a convenience.** DeepAI has no
`/v1/messages` route, so there is no direct `ANTHROPIC_BASE_URL` that works.
`scripts/zim-claude-deepai-proxy` must translate messages, tools, tool results,
streaming SSE, errors and usage. The unit/integration tests in
`tests/test-deepai-proxy.py` cover each direction; run them directly with
`python3 tests/test-deepai-proxy.py` (33 tests).

**Tool calls are native, and that is the point of the switch.** DeepAI honours
`tools`, `tool_choice` in all three forms, parallel calls, and `role: "tool"`. The
proxy translates `tool_use` → `tool_calls` and `tool_result` → `role: "tool"`
directly. There is no prompt contract, no fence parser and no splitter — if you
find yourself adding one, the endpoint has regressed and that is worth knowing
before you work around it.

**`stream` defaults to `true` on this endpoint.** A request that omits it gets an
SSE body even when the client asked for one JSON object. Every request the proxy
sends sets `stream` explicitly, and the fake upstream in the tests enforces the
same rule so a regression fails there instead of in front of a user.

**The model id is prefixed on the harness side and bare on the wire.** The harness
names models `deepai/glm-5.3-flash`; the upstream answers to `glm-5.3-flash`. The
prefix is stripped in `upstream_model()`. Anthropic tier names Claude Code invents
for background calls are mapped to the session's model, because DeepAI has no such
ids.

**The catalogue is key-gated, and the tier is authoritative.** `theosPerRequest ==
"0"` is the only definition of "free". The picker shows the tier first and the
Theos cost second. Do not convert Theos to a float and back when displaying the
free/paid distinction: `0` is the only definition of free, and rounding a small
paid cost would lie.

**`ANTHROPIC_API_KEY=""` is load-bearing.** Claude Code prefers
`ANTHROPIC_AUTH_TOKEN` (sent as `Authorization: Bearer`) and falls back to
`ANTHROPIC_API_KEY` (`x-api-key`). The fallback check is a truthiness test, so an
empty string means the auth token wins — and it also clears any real
`ANTHROPIC_API_KEY` inherited from the shell. Deleting that line breaks
authentication.

**The two pins in the LiteLLM venv are floors, not preferences.** `install.sh`
installs `litellm[proxy]>=1.100.1` and `uvloop>=0.22.1`, and lowering either
produces a failure that still *looks* healthy, which is why `tests/run-tests.sh`
asserts them by name:

- **`litellm>=1.100.1`** — older litellm only served Anthropic `/v1/messages` when
  the model's provider was `anthropic`. The optional proxy registers its models as
  `openai/*`, so the one route Claude Code used returned **500** while
  `/v1/chat/completions` kept working — the proxy looked fine and every request
  failed. (The DeepAI proxy is separate and does not use litellm.)
- **`uvloop>=0.22.1`** — litellm hardcodes uvicorn's event loop to uvloop on Linux
  (`litellm/proxy/proxy_cli.py`; no flag or env var overrides it). uvloop below
  0.22 imports `BaseDefaultEventLoopPolicy`, which **Python 3.14 removed**, so the
  proxy dies at startup and never binds its port.

**The LiteLLM venv is separate from anything else on purpose.** `litellm[proxy]`
requires `rich<14.0`, while `textual` 8.x requires `rich>=14.2` — an environment
holding both cannot resolve at all. Keep the DeepAI proxy stdlib-only so it never
joins that venv.

**A venv is built on the target machine, never shipped.** `pyvenv.cfg`, the
`bin/python` symlink and every console-script shebang bake in absolute paths and
one exact base interpreter, so a committed venv is not portable. `install.sh`
builds it under `$HOME/.local/share/zim-claude/venv` — outside the checkout, so it
can never be committed by accident.

**`config/litellm-config.yaml` is a starting point, not the live config.** The live
one is `~/tokenjuice/litellm-config.yaml`, beside the credential, and `install.sh`
only copies the template in when that file is missing — an existing one is never
rewritten, because the model names in it are the operator's.
`scripts/start-litellm.sh` defaults to the `~/tokenjuice` copy and only falls back
to the file beside the script in a fresh clone. `tests/run-tests.sh` asserts that
the installer, the wrapper and the proxy agree on that directory and on the model
name, so a rename in one place cannot silently drift from the others. Note that
`start-litellm.sh`'s `help` reads its own header with `sed -n '2,9p'`, so its
comment block must stay on lines 2–9.

**The key in `config/token` is revoked, public, and deliberately unloaded.** It is
the shared Token Juice key that used to make a fresh install work without a prompt.
The unlimited quota ended and the key was revoked, so it authenticates nowhere;
nothing reads it any more either — `install.sh`, both wrappers and the Windows port
all skip it, and `tests/run-tests.sh` fails if a loader comes back. It stays in the
tree as a marker (and because deleting it would only hide the history); new keys
are handed out through the [Discord](https://discord.gg/7dDwHj6fxf), not by editing
this repo. A scripted install can still supply a Token Juice key through
`ZIM_CLAUDE_TOKEN` for the optional proxy route, and an existing profile is never
overwritten. The same test allows only that one shipped key and fails the suite if
any other `tj_…`/`lfu_…`/`thk_…` key appears in a tracked file, so an accidental
paste is caught before it is committed rather than after it is pushed.

**The DeepAI key is not shipped and must never be.** It is cached at
`~/.local/share/zim-claude/deepai.key` (mode 600) and only read from there, from
`DEEPAI_API_KEY` / `ZIM_CLAUDE_API_KEY`, or from the DeepAI Code app's own saved
secret. The repository's tests run against a stub key and a fake upstream.

**Line endings are pinned in `.gitattributes`.** Git for Windows defaults to
`core.autocrlf=true`, which would rewrite the bash scripts on checkout and make
their shebangs unrunnable. The repo is pinned to LF and `.bat`/`.cmd` are handed
CRLF for cmd.exe's parser.

---

## 0x0C — FAQ

<details>
<summary><b>Is this actually free?</b></summary>

The 11 free models cost **0 Theos per call** — that is DeepAI's own
`theosPerRequest == "0"`, not a rounding of a small number. The paid models on the
same endpoint spend Theos, and the picker shows the cost before you choose. Set
`ZIM_CLAUDE_FREE_ONLY=1` and the paid ones are not even offered.

</details>

<details>
<summary><b>Does this modify Claude Code?</b></summary>

No. `claude` is the stock binary, unpatched, un-replaced. It is pointed at a
loopback URL with environment variables scoped to that one process. Nothing is
written to `~/.claude/settings.json`, nothing to your shell profile, and no
system-wide daemon is installed.

</details>

<details>
<summary><b>Why not just set <code>ANTHROPIC_BASE_URL</code> to DeepAI?</b></summary>

Because DeepAI has no `/v1/messages` route. Every turn would 404. The protocol
adapter is not optional — it is the entire mechanism.

</details>

<details>
<summary><b>Is the tool loop real, or emulated?</b></summary>

Real. DeepAI accepts `tools`, honours `tool_choice` in all three forms, returns
populated `message.tool_calls` with `finish_reason: "tool_calls"`, supports
parallel calls, and accepts `role: "tool"` with `tool_call_id`. The proxy
translates structurally. There is no prompt contract and no fence parser to
break.

</details>

<details>
<summary><b>What happens if DeepAI changes the API?</b></summary>

The proxy names the failure precisely instead of guessing: `426` means the lane
header is stale (update zim-claude), `400 model_not_found` means the catalogue
moved (pick another model), `402` means the key is fine but the balance is not.
The catalogue is fetched live on every run, so model additions and removals need
no code change.

</details>

<details>
<summary><b>Can I use my own proxy instead of the bundled one?</b></summary>

Yes — `ZIM_CLAUDE_PROXY_URL=http://127.0.0.1:9000` makes the wrapper skip starting
its own and point `claude` at yours. It must speak Anthropic Messages on the front
and reach DeepAI on the back.

</details>

---

<div align="center">

```
  ┌──────────────────────────────────────────────────────────────────────┐
  │                                                                      │
  │   $ zim-claude                                                       │
  │   ▸ 32 text models on api.deepai.org — 11 free                       │
  │   select 1-32 [4]: 4                                                 │
  │                                                                      │
  │   [ok] key        [ok] catalogue    [ok] proxy 127.0.0.1:41237       │
  │   [ok] tool loop  [ok] 320k window  [ok] 0 theos                     │
  │                                                                      │
  │   > _                                                                │
  │                                                                      │
  └──────────────────────────────────────────────────────────────────────┘
```

**Same client. Same tools. Same loop. Zero theos.**

<sub>Built for people who read the protocol spec before the pricing page.</sub>

</div>
