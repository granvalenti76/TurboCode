# TurboCode Configuration

TurboCode keeps application data under `~/.turbocode/`. Agent behavior and
execution tuning live in `~/.turbocode/config.json`.

The file is created during onboarding with validated defaults. Common active
options are also available in **TurboCode > Settings > Agents**.

## First launch

When `~/.turbocode/models.json` is missing, TurboCode creates the rest of the
layout and opens a setup sheet instead of writing a default model catalog:

1. **Welcome.** **Set Up Later** closes the sheet without writing the catalog,
   so the sheet returns on the next launch.
2. **Discovery.** TurboCode sends `GET /v1/models` to `127.0.0.1` on ports
   8080, 9931, 1234, 11434, 8000 and 1337, and to any address typed in
   **Another machine**. A server that also answers `GET /props` is listed as
   llama-server: its context window and vision support are read from it. A
   server whose `GET /health` names a `loaded_model` with `model_ready` and
   `apc_enabled` is listed as MLX VLM (`mlx_vlm.server`): its loaded model is
   preselected and images are on, but its reported context limit is the
   model's maximum rather than what fits in memory, so the context is chosen.
   A server whose `GET /health` carries Fermion's name is listed as Fermion,
   with the context window it was started with.
3. **Review.** For llama-server and Fermion nothing has to be entered. For other
   OpenAI-compatible servers, choose the context window the model was loaded
   with. A short request asks the model to call a test tool; the result is
   shown but does not block setup.

**Create and Start** writes `models.json` with the chosen server as the `llama`
entry and the built-in DeepSeek and Anthropic entries, which stay unused until
a key is added.
An existing `models.json` is never overwritten by this sheet.

To start a llama-server with the recommended model and flags, see
[LLAMA_SERVER.md](LLAMA_SERVER.md).

## Local server in Settings

**Settings → Providers → Local Server** points the `llama` entry at a running
server without editing `models.json`. Choose the kind of server (llama-server,
MLX VLM, Fermion, or another OpenAI-compatible server) and its address; the same
detection as the setup sheet fills in the loaded model and image support, and
preselects the kind it recognizes. The context window starts at 32K and is
read from the server only for llama-server and Fermion.

**Apply** rewrites only the entry's address, model, context window and
`supportsVision` (unset for llama-server, `true` for MLX VLM, `false`
otherwise). For Fermion it also stores the reasoning levels in
`reasoningConfiguration`, with `"requestFormat": "fermion"` so they are sent in
the fields Fermion reads; choosing another server removes both. Token budgets
set by hand are kept. The display name, temperature and every other model are
kept; the display name follows the model only when the model
changes. The file is re-read just before the write, so hand edits made while
Settings was open are preserved.

## Images for models without vision

**Settings → Providers → Images** lets an Apple model describe an image for a
chat model that cannot see it, such as Neutrino-2 or DeepSeek. It is off by
default. Models with their own vision still receive the image directly.

1. In Apple's **Terminal** app, run `fm serve` and keep the window open. Apple
   refuses PCC when the command is started from any other app.
2. Turn on **Read images for models without vision** and choose a reader.

| Reader | Where the image goes | Limit |
|---|---|---|
| Apple PCC | Apple Private Cloud Compute | Daily; Apple does not publish it |
| Apple on-device | Stays on this Mac | None |

The choice in Settings is the default. When an image is attached, the composer
offers the same choice for that message. TurboCode never switches reader by
itself: if PCC reaches its limit, the message and its image stay in the
composer until you choose another reader.

TurboCode sends the image and the text of your message to `fm serve` at
`http://127.0.0.1:1976`, then passes the description to the chat model. **Read
by** under the sent message shows that description. It is saved with the chat;
the image is not. The description is written in English and covers first what your
message asks about, then the whole image; text in the image is quoted in its own
language, and the chat model answers in yours. This setting is separate from **Experimental → Enable Apple
PCC**, which offers PCC as a chat model. Codex and images returned by tools are
not covered.

## Anthropic

**Settings → Providers → Anthropic** stores the API key in the Keychain under
the account `anthropic`; the built-in `anthropic` entry in `models.json` names
it with `"credential": "anthropic"`. Existing catalogs gain the entry at the
next launch, with `claude-haiku-5-5` as its model. The entry is added once:
removing it from `models.json` keeps it removed (see
[Built-in hosted entries](#built-in-hosted-entries)).

Once a key is saved, **Anthropic model** in the same pane lists the models the
key can use, read from Anthropic's `/v1/models`, and writes the choice into the
entry's `modelName` and display name. The file is re-read just before the
write. `contextWindowTokens` is not changed by the choice: it defaults to
200,000 for Anthropic entries, and autocompaction runs at a percentage of it.
**Context window** in the same section sets it to 50,000, 100,000, 150,000 or
200,000, without the steps the model's `max_input_tokens` does not accept; a
value written by hand stays listed. Choose it to bound cost: Claude Haiku 5.5
charges a higher rate for a prompt past 100,000 tokens, so `100000` with the
default 80% threshold compacts at about 80,000. Every turn resends the whole prompt, so the
composer's **Session tokens** (the sum over turns) grows much faster than
**Context**, which shows the last request's prompt against this value.

The choice also writes the model's reasoning contract into the entry's
`reasoningConfiguration`: `mode: requestEffortLevel` with the effort levels the
catalog reports in `serverEffortLevels`, and `thinkingOffMode`, which says how
Off is sent (`disabled` or `between_tools`) or that the model cannot turn
thinking off (`unavailable`, which hides Off in the composer). Opening
Providers re-reads the catalog and updates these fields when they differ, as
llama-server levels are re-read from `/props`. The composer sends the chosen
level as `output_config.effort`; with no choice the model's default applies.

Requests use Anthropic's Messages API with `anthropic-version: 2026-10-21`,
not its OpenAI-compatible endpoint. On that version `temperature` and `top_p`
are rejected, so the entry's `temperature` is not sent. Thinking runs in
adaptive mode with summaries shown in the reasoning view. Anthropic sessions
keep every earlier turn, completed tool exchanges included, because signed
thinking blocks are invalidated when history changes; this also keeps the
prompt cache prefix stable.

Debug builds append one line per Anthropic request to
`~/.turbocode/diagnostics/anthropic-cache-usage.jsonl`: input tokens billed at
the full rate, read from the cache and written to it, output tokens, tool
calls, the stop reason, and `prefixDigest`, a short hash of the tools and
system text. Only counts and the hash are written. Read tokens should grow
from turn to turn; if they fall to zero while `prefixDigest` changes,
something in the tools or system prompt varies between requests.

## DeepSeek

**Settings → Providers → DeepSeek** stores the API key in the Keychain under
the account `deepseek`, named by the built-in `deepseek` entry. Once a key is
saved, **DeepSeek model** lists the models DeepSeek's `/models` returns for
the key and writes the choice into the entry's `modelName` and display name
(derived from the id, such as "DeepSeek V4 Flash"). The file is re-read just
before the write. The list carries no capabilities, so `contextWindowTokens`
and `reasoningConfiguration` are left as they are; there is no context window
control because DeepSeek bills every prompt at one rate.

## Built-in hosted entries

The DeepSeek and Anthropic entries are added to `models.json` once, by the
setup sheet or at the first launch that knows them. Their ids are then listed
in `~/.turbocode/offered-models.json`, and an entry removed from `models.json`
is not added again. Delete an id from that file to have its entry restored at
the next launch. The local `llama` entry is always restored, because profiles
and the fallback runtime refer to it.

## Configuration Boundaries

- `config.json` controls agent, orchestrator, execution, skill, and Git policies.
- `models.json` defines model endpoints and capabilities.
- API keys and other secrets belong in the macOS Keychain.
- `SKILLS/**/SKILL.md` contains legacy user-level reusable instructions.

Never place credentials in a TurboCode JSON file.

## Composer profiles

The composer lists On-device, Codex, Llama, DeepSeek, and Anthropic, followed
by custom profiles. Anthropic can be the model of a custom profile and of a
delegating profile, but not a delegated worker yet, and its profiles have no
greedy mode because the Messages API takes no sampling values. Each default
opens a reasoning submenu for that destination; a provider-managed
configuration uses Automatic. Choosing an option selects the
profile and effort together. The retired On-Device Delegation entry is absent;
selecting a profile also exits that mode in older conversations.

In **Profiles > Llama > Display name**, Save updates only the model entry's
`name` in `models.json`. It preserves `id`, `modelName`, endpoint, and capability
settings. The visible name refreshes without rebuilding the conversation.
In **Profiles > Codex > Default model**, choose the direct profile's model;
custom Codex profiles retain their own model configuration.

### Experimental Dynamic routing (Llama and on-device)

Enable **Dynamic** below the composer to start without tools and select a native
tool package before each turn. The adjacent status opens a popover showing the
package, actual session tool names, routing duration, and classifier source.
The active Llama or Apple On-Device column in Tools follows this session snapshot. Custom profile
allowlists still apply; external plugin/MCP catalogs are excluded in this experiment.

The prototype loads `TextEncoder.aimodel` and `tokenizer/tokenizer.json` from a
user-provided external model directory lazily using CoreAI. The model asset is
deliberately not bundled with the repository; provision it separately before
enabling Dynamic routing. No Python conversion is needed at runtime. Missing or
failed assets, and similarity below `0.772`, restore the configured profile’s
default tools, with the reason visible in the popover. Similarity scores are not
confidence probabilities. The first request includes model loading; later
requests reuse the encoder and cached package embeddings. Repeated tool sets
keep the provider session; changed tool definitions can reduce KV-cache reuse.

Semantic routing uses one short description per category and selects the highest
cosine similarity when the score reaches `0.772`. There are no keyword gates or
capability penalties. The encoder's multilingual representations handle the
request language.
Both requests and category descriptions use the `query: ` prefix recommended by
E5 for semantic similarity. The local export accepts 512 tokens, including the
prefix and special tokens, so longer requests are truncated before inference.
Profile permissions and the backend's tool tier still constrain the installed tools.
Dynamic routing is available for standalone Llama and Apple on-device profiles.

To verify bilingual routing against the external encoder (rather than fallback),
run the focused suite with the test-runner environment variable:

```sh
TEST_RUNNER_TURBOCODE_EVALUATE_ANCHORSIGNAL=1 xcodebuild test -project TurboCode.xcodeproj -scheme TurboCodeEvaluations -destination 'platform=macOS' -only-testing:TurboCodeEvaluations/DynamicRoutingTests
```

## Image input capability

Images dropped on the main view are offered only to models that can read them.
Llama-server entries in `models.json` may declare this explicitly:

```json
{
  "supportsVision": true
}
```

When `supportsVision` is absent, TurboCode asks the running server through
`modalities.vision` on its `/props` endpoint, so the answer follows the model
actually loaded. Set the value for OpenAI-compatible servers without that
endpoint. Apple on-device uses the system model's reported capability. Other
backends do not accept images.

Coding and Studio sessions follow the same rule. In Studio the image reaches
only the model: it is not copied into the VM, so `vm_exec` and `vm_file` cannot
open it unless the file is also in the shared folder.

The opposite direction uses the `vm_view_image` tool: a Studio model with
vision can look at a PNG, JPEG, GIF, or WebP file of at most 10 MB that exists
in the VM, for example a screenshot it rendered. The same vision rule decides
whether the image is returned, and it is asked again on every call.

Images are resized to at most 1568 px on the longest edge and are never written
to disk. Stored sessions keep only a `[Image: name]` marker in the message text,
and a rebuilt session replaces earlier images, including those a tool showed
the model, with a text placeholder.

## Repository map model capability

Each entry in `models.json` may declare the context budget and repository-map
level used by that backend:

```json
{
  "contextWindowTokens": 32768,
  "repositoryMap": "compact"
}
```

`repositoryMap` accepts `none`, `compact`, or `enhanced`. The default Llama and
Apple PCC profiles use `compact` with a conservative 32k context assumption.
DeepSeek uses `enhanced`, which adds imports and type relationships to focused
map queries. Apple on-device never receives the repository-map tool, including
when it is acting as orchestrator; the configured delegate maps the workspace.

## Remote reasoning control

Reasoning ownership is configured explicitly per compatible remote model under
**TurboCode > Settings > Reasoning**. TurboCode never infers the request format
from the model name.

`serverManaged` is the backward-compatible default. It adds no reasoning fields
to the request, leaving behavior to the endpoint's launch and template setup:

```json
{
  "reasoningConfiguration": {
    "mode": "serverManaged"
  }
}
```

`requestTokenBudget` sends the selected budget and thinking switch with each
request. A missing `maximumTokenBudget` means unlimited for the highest product
level:

```json
{
  "reasoningConfiguration": {
    "mode": "requestTokenBudget",
    "lowTokenBudget": 512,
    "mediumTokenBudget": 2048,
    "highTokenBudget": 8192
  }
}
```

Use request-level control only when the endpoint's chat template supports these
fields. Settings validates finite budgets before atomically updating
`models.json`; unrelated endpoint metadata is preserved.

## Xcode build and test execution

Capable standalone and delegated models receive the flat `xcode_project` tool.
It supports project inspection, builds, and tests; Apple on-device does not
receive it. Xcode command arguments are passed directly to `xcrun` without shell
interpolation. Structured results are read with `xcresulttool` and compacted
before they reach the model.

TurboCode leaves DerivedData under Xcode's normal management, so tool calls reuse
the same incremental build state as builds started in the Xcode application.
Individual result bundles are created in temporary storage and removed after
TurboCode extracts diagnostics. Xcode operations use
`execution.maximumCommandTimeoutSeconds`, up to the supported 600-second limit.

## Xcode MCP

`experimental.xcodeMCPEnabled` enables the opt-in `xcode_mcp` gateway. It
connects to the Xcode-provided service through `xcrun mcpbridge` over stdio,
discovers advertised tools with `tools/list`, and forwards calls with
`tools/call`. Xcode must be open on the intended project and **Allow external
agents to use Xcode tools** must be enabled in Xcode Intelligence settings.

The gateway preserves MCP JSON schemas and rich result content, including
`isError`, structured content, images, and resource references. It is separate
from TurboCode's local `xcode_project` wrapper and is never added to delegated
worker profiles.

## Xcode ACP agent

The `TurboCode` app target embeds the native ACP helper at
`TurboCode.app/Contents/Helpers/turbocode-acp`. Register that absolute path in
Xcode's **Add an ACP Agent** screen with the name `TurboCode` and no
interpreter. The helper receives the session workspace from Xcode and keeps
provider configuration in the external `~/.turbocode/models.json` file; the
registration does not accept or store credentials. During `session/new`, the
helper exposes enabled, credential-ready configurations through the ACP
`configOptions` model selector. `session/set_config_option` changes only that
ACP session and is snapshotted when the next turn is admitted; an in-flight
provider operation is never switched underneath. Consecutive turns with the
same selection keep the session and provider cache alive; changing the model
rebuilds only that ACP session before its next turn.

See [ACP_AGENT_SETUP.md](ACP_AGENT_SETUP.md) for the complete registration and
smoke-check procedure.

## Model request time limits

Requests to a language model have no time limit, on any provider, and neither
do delegated workers. A model can stay silent for minutes while it processes a
prompt, so TurboCode does not treat that silence as a failure. Connection errors
still end the turn; otherwise press **Stop** to end a request. If a server
disappears without closing the connection, the turn waits until you press Stop.
Tool commands keep their own timeouts, including the Xcode verification that
follows a delegated task.

## Connectors

Connectors are built in; there is no file to edit and no endpoint to
configure. Each one talks to a named app over MCP on `127.0.0.1` and is turned
on per session from **Connectors** in the sidebar. The choice is saved with the
session (`connectors` in the session file) and is empty by default.

| Connector | App endpoint | Available in |
| --- | --- | --- |
| Prassitele (sculpting tool, not yet available on GitHub) | `http://127.0.0.1:48765/mcp` (Agent › Agent Server (MCP) in the app) | Coding, Studio |
| Safari | `safaridriver --mcp`, the Safari MCP switch in **Settings › Agents** | Coding |

Safari keeps its single switch for all Coding sessions; the Connectors page
shows the same value.

## Web Search

Web Search gives a session the `web_search` tool. Two providers can back it,
and both are set in **Settings › Permissions › Web Search**:

- **SearXNG** (free): turn on **Use SearXNG first** and enter an instance URL,
  either your own (for example `http://localhost:8080`) or one picked from the
  public directory at [searx.space](https://searx.space). The instance must
  allow JSON results (`search.formats` includes `json` in its `settings.yml`);
  many public instances do not, and **Verify** reports it. The switch and URL
  are stored in UserDefaults (`webSearch.searxngEnabled`,
  `webSearch.searxngURL`). Results are the engines' short summaries.
- **Brave Search** (paid): save an API key. It is stored in the Keychain
  (account `brave-search`), never in a file. Brave's LLM Context API
  (`POST https://api.search.brave.com/res/v1/llm/context`) returns the relevant
  text of each page. **Verify** runs one search and shows the monthly quota.

With both configured, SearXNG is tried first; Brave answers only when SearXNG
fails (unreachable, JSON disabled, rate limited), and the model is told which
provider answered. An empty SearXNG result does not fall back.

With a provider configured, a **Web Search** switch appears next to the
connectors on the Coding and Studio home views and on the Connectors page. It
is off in every new session; the choice is saved with the session as the
`web-search` entry of `connectors`.

The tool runs on the Mac in both domains, so the key never enters the Studio
VM and a SearXNG instance on `localhost` is reachable from Studio too. Only the
model's query (plus an optional freshness filter, and for Brave a country
code) is sent, to Brave's fixed host or to the SearXNG URL you entered; the
model never chooses a URL. The context budget per search is an eighth of the
model's `contextWindowTokens`, between 1,024 and 8,192 tokens; Apple's
on-device model uses 1,024. Delegated workers never receive the tool.

## Studio

Studio runs multi-purpose work in one managed Linux VM built on Apple
Containerization. It is configured in **Settings › Studio**; nothing about it
lives in `config.json` or `models.json`.

| Setting | Stored as (`UserDefaults`) | Default |
|---|---|---|
| Enable Studio | `coworkEnabled` | off |
| Processors | `coworkCPUs` | 4 |
| Memory (GB) | `coworkMemoryGiB` | 4 |
| Network access | `coworkNetworkEnabled` | on |
| Sidebar mode (Coding or Studio) | `activeSessionDomain` | Coding |

Resource and network changes apply the next time the VM starts. The VM
restarts automatically (about 0.4 s) when a session with a different shared
folder or resource configuration needs it.

### Files

Everything lives under `~/.turbocode/cowork/`; deleting the folder (or
**Remove Studio…**) uninstalls Studio. Sessions are kept.

| Path | Contents |
|---|---|
| `installed.json` | Pins of the installed guest and the time its self-test passed |
| `kernel/vmlinux-<sha>` | Guest kernel, verified by SHA-256 before installation |
| `store/` | Containerization content store: OCI image, init filesystem |
| `vm/base-<digest>.ext4` | Read-only root filesystem unpacked from the pinned image |
| `vm/writable.ext4` | Persistent writable layer; **Reset VM…** deletes it |
| `outbox/<session>/` | A session's `/out` folder: deliverables waiting for review |

### Guest image

The kernel, image, and init filesystem are pinned by digest in
`CoworkImageDescriptor`. They come from
[TurboCode-Cowork-Image](https://github.com/granvalenti76/TurboCode-Cowork-Image)
releases, but TurboCode never reads a release at runtime: a new guest always
requires a TurboCode change. When the pinned image changes, the next
installation discards the old base and the writable layer.

The app target carries the `com.apple.security.virtualization` entitlement
required by Virtualization.framework. The ACP helper does not link
Containerization.

### Session keys

Session files in `~/.turbocode/sessions/` gain two optional keys: `domain`
(`coding` or `cowork`; absent means `coding`) and `coworkFolder` (the Mac
folder shared read-only at `/work`). Older TurboCode versions ignore both.

## Agent Tuning Schema Version 1

```json
{
  "agent": {
    "responseStyle": "balanced",
    "verifiesChanges": true,
    "autoCompactThresholdPercent": 80
  },
  "execution": {
    "allowNetworkAccess": true,
    "defaultCommandTimeoutSeconds": 30,
    "maximumCommandTimeoutSeconds": 120,
    "maximumToolOutputCharacters": 12000
  },
  "git": {
    "allowsCommits": true,
    "allowsRemoteWrites": true,
    "confirmsDestructiveOperations": true
  },
  "orchestrator": {
    "delegateModelID": "llama"
  },
  "schemaVersion": 1,
  "skills": {
    "discoversUserSkills": true
  }
}
```

TurboCode also accepts the 0.1.0 form with `schemaVersion: 0`, or without a
schema marker, when all values are valid. Onboarding normalizes that file to
schema version 1. Unknown future schema versions and invalid values are left
untouched so the original file can be corrected or restored.

## Profile Schema Version 2

`profiles.json` stores custom model profiles in a versioned envelope. Version 2
adds the coordinator/worker route fields used by structured delegation while
remaining compatible with version 1 profiles:

```json
{
  "version": 2,
  "profiles": [
    {
      "baseModelID": "codex",
      "workerModelID": "llama",
      "toolIDs": ["delegate_task"]
    }
  ]
}
```

Version 1 profile envelopes remain readable and are upgraded atomically during
onboarding. Missing worker or Codex selections retain their documented
fallback behavior.

## Agent

`responseStyle` accepts `concise`, `balanced`, or `detailed`. `balanced` is the
default and adds no fixed length or depth constraint: the shared personality
adapts the response to the request and its actual complexity. `concise` and
`detailed` remain explicit overrides supplied to every model.

`verifiesChanges` tells the agent to run the most focused available build or test
after changing source code. It does not bypass execution permissions.

`autoCompactThresholdPercent` compacts a llama-server or Anthropic conversation before
the next message once the previous turn filled at least that share of the
context window. It accepts `0` (off) or a value from `50` to `95`; the default
is `80`, and files without the key get it. The compaction is the same as
`/compact`: the first request and the newest exchanges are kept whole, completed
tool calls become one-line receipts, and raw tool output is dropped. It runs only
between turns, never inside a running tool loop. The fill is measured against
the `n_ctx` llama-server reports in `/props`, or for Anthropic against the
entry's `contextWindowTokens`, using the prompt size the last request reported.
The summary replays no earlier thinking, so Anthropic's signed thinking stays
valid. Other providers report no fill and are not compacted.
The same option is under **TurboCode > Settings > Agents > Context**.

## Orchestrator

`delegateModelID` selects the model used by `call_powerful_model` while the Apple
on-device model is running in orchestrator mode. The value must match an enabled
model ID from `~/.turbocode/models.json`, such as `llama` or
`deepseek`. Models that require credentials must also be configured in the macOS
Keychain. The same option is available under **TurboCode > Settings > Agents**.

If the selected model is missing, disabled, or lacks its required credential,
TurboCode falls back to the first configured local model and then to another
configured enabled model.

## Execution

`defaultCommandTimeoutSeconds` is used when a tool call does not request a
timeout. Valid values are 5 through 600 seconds.

`maximumCommandTimeoutSeconds` caps model-requested timeouts. It must be at least
the default timeout and no greater than 600 seconds.

`maximumToolOutputCharacters` caps combined command output returned to the model.
Valid values are 1,000 through 30,000 characters.

`allowNetworkAccess` controls network access for commands executed by the bounded
runner. It does not affect model-provider connections made by TurboCode itself.

## Skills

`discoversUserSkills` controls automatic discovery of user-created skills. The
built-in `turbocode` and `skill-creator` skills remain available when this option
is disabled.

TurboCode discovers valid `SKILL.md` files from these scopes:

- `~/.turbocode/SKILLS/**/SKILL.md` for legacy user-level skills;
- `~/.agents/skills/**/SKILL.md` for Codex-compatible user skills;
- `.agents/skills/**/SKILL.md` in the active workspace and its parent directories.

Every file starts with YAML front matter containing a lowercase kebab-case
`name` and a non-empty `description`, followed by a non-empty Markdown instruction
body. The model sees the catalog and loads a matching body on demand.
`/skill <name>` and `/<name>` explicitly select one skill for the current request.

The `Skill` type supplied by `foundation-models-utilities` is an internal adapter
for Foundation Models dynamic instructions. It does not discover or parse
`SKILL.md`; disk-backed skills remain TurboCode's provider-neutral product format.

## Git

`allowsCommits`, `allowsRemoteWrites`, and `confirmsDestructiveOperations` define
the policy contract for the structured Git service. The service supports init, status,
diff, history, branches, staging, commits, merge/rebase flows, remotes, fetch,
pull, and push without routing Git through the shell tool.

Commit and remote-write policies are enforced before process launch. Discard,
clean, hard reset, rebase, force-delete, and force-push operations require the
user's approval by default. Git arguments are passed directly to `/usr/bin/git`;
they are never interpolated into a shell command.

## Validation And Recovery

TurboCode decodes missing sections and fields with version-appropriate defaults.
Unknown additional fields are ignored.

TurboCode does not overwrite a malformed file, unsupported future schema, or
configuration containing invalid ranges. The Agents settings pane displays the
validation error together with the affected configuration field. Correct the
file and choose **Reload Configuration**.

Settings writes use atomic replacement. Manual changes are loaded on app launch
or when **Reload Configuration** is selected.
