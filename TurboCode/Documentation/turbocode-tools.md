# TurboCode Tool Calls

TurboCode gives each model only the tools supported by its runtime profile and
the current workspace. The exact set therefore varies with the selected model,
custom profile, installed skills, configured worker, repository-map support,
and whether a workspace is open.

Profiles are the only authority that enables runtime tools: every resolved
tool is registered directly. Skills never reveal, hide, activate, or deactivate
tool capabilities; `load_skill` only adds a selected instruction body to the
current task.

Custom profile overrides keep one model selection and one explicit capability
list. Including `delegate_task` is the profile's only orchestration signal: it
enables delegation to the configured worker and progressively reveals the
worker settings in the profile editor. Custom On-device, Llama, DeepSeek, and
Codex profiles can act as coordinators; Apple PCC, Llama, and DeepSeek can act
as workers. The built-in On-device profile remains direct and does not include
the capability by default.

## Product and discovery

### `turbocode_guide`

Searches this official, versioned TurboCode documentation. It is intended for
questions about the product, supported workflows, models, settings, safety, and
available tools; it does not inspect the user's source code.

The composer also provides `/documentation`. This application command opens the
same native guide widget locally, using the overview documentation, so it works
even when a custom profile does not expose `turbocode_guide` to its model.

The composer also provides `/task <instructions>`. This application command
starts one independent coding worker through the configured delegate runtime,
without asking the active model to emit `delegate_task`. The typed worker result
is added to the current conversation and remains available to the next turn.

### `list_workspace`

Lists one workspace-relative directory with structured file metadata and a
native timeline presentation. It is the preferred tool for directory browsing.

### `swift_workspace_map`

Builds or queries a compact map of Swift declarations without reading complete
files. Its `overview`, `symbols`, `related`, and `refresh` actions help models
locate types, functions, signatures, and likely related files while conserving
context. It is available only when the selected profile supports a repository
map.

### `ripgrep`

Uses ripgrep for flexible, read-only workspace exploration. Its `files` action
discovers paths, while `search` finds literal text or regular-expression
patterns with optional path, glob, case, hidden-file, context-line, and
files-only controls. Ripgrep respects repository ignore files by default and
returns workspace-relative evidence without choosing an exploration strategy
for the model. The persisted capability identifier remains `grep` so existing
custom profiles automatically receive the replacement tool.

Ripgrep is an external prerequisite and is not bundled with TurboCode. Install
it with `brew install ripgrep`, then relaunch the app. TurboCode resolves `rg`
from common Homebrew locations or `PATH`; `TURBOCODE_RG_PATH` supports a
nonstandard executable location.

## Reading and changing files

### `read_file`

Reads a focused, numbered UTF-8 range from a workspace file and returns a
revision token. Output is capped by the shared execution policy, stops on a
source-line boundary, estimates its token cost, and reports the exact next
range when more requested lines remain. Models use the revision to avoid
applying edits to stale file contents.

### `edit_file`

Applies one or more revision-bound line edits for Foundation Models-compatible
profiles. It supports creating files, replacing or deleting ranges, inserting
before or after a line, and replacing a complete file. Related changes are
validated atomically and produce Review and Undo receipts.

### `apply_edits`

Provides Codex with the same atomic, revision-bound editing service used by
`edit_file`, using a Codex-compatible multi-file schema. It produces the same
Review and Undo receipts and preserves the same workspace safety checks.

### `write_ondevice`

Uses a deliberately small schema for Apple on-device models to create or
replace one root-level workspace text file. The write still passes through the
normal atomic Review and Undo path.

### `file_system`

Performs bounded workspace file operations. Supported operations are `info`,
`find`, `createDirectory`, `write`, `append`, `copy`, `move`, and `delete`;
`list` remains for compatibility, while `list_workspace` is preferred.
Text writes use the change-review transaction, and permanent deletion requires
approval.

### `remove_file`

Removes one workspace file through an explicit approval request. It is separate
from general editing so destructive intent stays visible and reviewable.

### `safari_mcp`

Controls Safari through TurboCode's experimental Safari MCP integration. It is
available only after enabling Safari MCP in **Agents > Experimental** and while
the current Safari browsing context remains valid. TurboCode keeps the
capability disabled by default, does not register it when the opt-in is off,
and reports lost or unavailable browsing contexts as bounded tool failures.

Safari MCP is a coordinator-only capability. It is never passed to delegated
workers, whose tool surface remains restricted to the configured workspace and
worker profile boundaries.

### `xcode_mcp`

Discovers and calls the tools exposed by Xcode's official MCP service through
`xcrun mcpbridge`. It is disabled by default and requires **Agents >
Experimental > Xcode MCP**, plus Xcode's **Allow external agents to use Xcode
tools** permission. Use `list_tools` first, then `call` with an exact advertised
tool name and a JSON object. This gateway is distinct from `xcode_project`:
the latter is TurboCode's local compact build/test wrapper, while this tool
uses Xcode's live MCP service. It is coordinator-only and is never delegated.

## Build, test, packages, and Git

### `xcode_project`

Inspects Xcode projects or workspaces, builds a scheme, or runs its tests. Its
`inspect`, `build`, and `test` actions invoke the selected Xcode toolchain and
return compact structured diagnostics from the result bundle. It is unavailable
to tool tiers that cannot safely operate Xcode.

### `swift_package_manager`

Manages Swift packages through a structured wrapper. It can `initialize`,
`addDependency`, `addTargetDependency`, `resolve`, `update`, `build`, `test`,
`run`, `clean`, `reset`, `describe`, `showDependencies`, and `dumpPackage`.
Manifest changes are reviewable, while execution, network access, output, and
filesystem writes remain bounded by Agent Settings.

### `git`

Inspects and manages the workspace repository. Supported operations include
`init`, `status`, `diff`, `stagedDiff`, `log`, `branches`, `remotes`, branch
creation and switching, staging and unstaging, commits, `fetch`, `pull`, `push`,
`merge`, `rebase`, abort and recovery operations, discard, clean, reset, and
branch deletion. Destructive operations and history rewrites use the configured
approval gates; remote writes also respect Agent Tuning and network policy.

### `bash`

Runs bounded non-Xcode commands inside the active workspace when no dedicated
structured tool covers the operation. Time, output, network access, and writable
paths follow Agent Settings. TurboCode prefers its Xcode, SwiftPM, Git, search,
and file tools whenever they apply.

## Markdown skills and orchestration

TurboCode's product-level Markdown skills are provider-neutral `SKILL.md`
instruction files. Their name and description form the active profile's session
catalog; their body is loaded only when relevant. A user-created skill belongs at
`.agents/skills/<name>/SKILL.md` in the active workspace. Keep its instructions
self-contained and use clear workspace-relative paths for any supporting project
files.

Foundation on-demand integrations are a separate catalog. In the current
implementation, `/mcp` asks the model to list integrations registered through
Foundation Models' `Skills` mechanism, such as Safari MCP. This internal
implementation detail does not change the Markdown `SKILL.md` format. Plugin
tools and ordinary tools are not members of either catalog.

### `load_skill`

Loads the instructions of one installed skill on demand. The tool is registered
only when the active profile has access to at least one skill. `/skill <name>` and
`/<name>` are explicit host-side selections and do not depend on the model first
choosing the tool itself.

`/skills` lists only the Markdown skills available to the active profile. It does
not list Foundation on-demand integrations, MCP tools, plugin tools, or ordinary
tools. `/mcp` is the model-facing request for the separate Foundation catalog.

### `create_skill`

Creates a reusable Codex-compatible skill under the active workspace's
`.agents/skills` directory. It validates the skill name and content, refuses to
overwrite an existing skill, and presents the created file through Review and
Undo.

### `delegate_task`

Sends one goal to a worker with optional `worker_id` and a coarse execution mode:
`coding` or `text`. Coding workers receive the complete worker tool bundle
configured by the active profile and can use those tools throughout the active
workspace. Text workers receive no session tools and return prose to the
coordinator. TurboCode creates activity identifiers and runtime bookkeeping
internally, keeps each tool's workspace, review, and approval boundaries, and
returns a structured result. The coordinator remains responsible for the final
user-facing response.

The coordinator does not invent per-file scopes, per-tool allowlists, tool-call
budgets, or verification policies during a model turn. Any future granular
worker restrictions must be explicit profile configuration, while the current
contract exposes only the goal, coding/text choice, and optional destination.

Use the exact `worker_id` from the active profile catalog to select a worker
by role and tools. Without it, the harness chooses a free slot. Unknown or busy
targets are reported without substituting another worker. Retry a busy target
after completion, without polling. Background acceptance records the requested
destination; terminal results include the actual worker ID and name. Keep
planning and integration with the coordinator, parallelize independent file
scopes within profile capacity, and run final QA after integration.

### `call_powerful_model`

Provides the older free-text delegation path used by the experimental
on-device orchestrator. It remains implemented for compatibility, but new
custom profiles that include **Delegate Task** should use the safer, structured
route.

### `connector`

The gateway to the built-in connectors, such as Prassitele. A connector lets
the model work with one named app on your Mac through the operations that app
publishes over MCP on the loopback interface (`127.0.0.1`). It is registered
only for a session in which you turned a connector on in **Connectors**, and it
reaches only the connectors enabled for that session. Use `list_tools` first,
then `call` with an exact advertised tool name and a JSON object.

Turning a connector on is the approval: its calls are not confirmed one by one.
Images a connector returns, such as a view of a sculpture, are shown to models
with vision and left out for the others. The gateway is never passed to
delegated workers and is not available to the Codex backend.

### `web_search`

Searches the web and returns numbered sources with their URLs and text. It
uses your SearXNG instance first when it is on (free, short summaries), and
Brave Search when a key is saved (paid, the relevant text of each page); Brave
answers only when SearXNG fails, and the result says which one answered.
Configure both in **Settings › Permissions › Web Search**. The tool is
registered only when a provider is configured and you turned **Web Search** on
for the session, next to the connectors on the home view or in
**Connectors**. It is off in every new session.

Turning it on is the approval: searches are not confirmed one by one. Only the
model's query, with an optional freshness filter and country code, is sent, to
the SearXNG URL you entered or to Brave; the model cannot choose a URL. The
tool runs on the Mac in Coding and Studio sessions alike, so the key never
enters the Studio VM. Each search uses
a context budget sized to the model's window. It is never passed to delegated
workers.

### `task_list`

Shows the steps of the model's work in a light frame above its reply and marks
each one as it goes: an empty dot for a step not started, a ring for the step
in progress, a filled dot when it is done. Using it is mandatory for any
operation: the system prompt says so right after the model's identity, in a
"Task list" area that a custom prompt cannot remove. The model calls `set`
with one to eight short steps, then `update` with a step number and `active`
or `done`. Calling `set` again, for example to add work found along the way,
keeps the state of steps with an unchanged title and updates the same frame.
A new request gets a new list, and steps the model never finished stay empty.
The frame is saved with the session.

The `tasks` and `plan` skills, built into every Coding and Studio session, tell
the model how to split and track the work and when to plan first.

It changes nothing on the Mac or in the Studio VM, so it is part of every
Coding and Studio session, custom profiles included, and cannot be removed in
Profiles. Delegated workers do not get it: they report to the coordinator, not
to you.

## Studio VM tools

Studio sessions have a fixed tool surface: the product guide, Markdown skills
when installed, and the tools below. They act only inside the isolated
Studio Linux VM. No Coding profile, default or custom, can include them, and a
Studio session never receives workspace, Git, Xcode, SwiftPM, Safari, Xcode
MCP, plugin, or delegation tools that could read or change the Mac. The one
exceptions are `connector`, only in a session where you enabled a connector
(it talks to a named app, not to the Mac's shell or files), and `web_search`,
only in a session where you turned it on (it sends a query to SearXNG or
Brave and reads nothing on the Mac), and `task_list`, in every Studio session
(it only draws progress in the chat).

### `vm_exec`

Runs a bash command inside the Studio VM as the unprivileged `cowork` user.
Commands start in the session's own directory under `/home/cowork/sessions/`.
The VM boots on first use and output keeps its beginning and end when long.
There is no per-command approval: the VM is the boundary, any shared Mac folder
is mounted read-only at `/work`, and deliverables in `/out` reach the Mac only
through an approved export.

### `vm_file`

Reads numbered line ranges, writes whole files, or lists a directory tree inside
the Studio VM. Relative paths start at the session directory. File content is
delivered on standard input, so it is written exactly as given without shell
interpretation. Writes are limited to 1 MB; larger artifacts are generated with
`vm_exec`.

### `vm_export`

Declares the session's work finished and returns the files in `/out` that the
user will be offered, with sizes. It copies nothing: deliverables reach the Mac
only when the user opens **Review & Export** (from the toolbar folder menu or
the composer) and approves each file. Build folders such as `node_modules`,
`.venv`, and `.git` and symbolic links are never offered.

### `vm_view_image`

Shows the model an image file from the VM, such as a Chromium screenshot or a
downloaded picture, so it can check its own work. It accepts PNG, JPEG, GIF, and
WebP files up to 10 MB and resizes them like images dropped on the composer.
The image goes only to the model: nothing is copied to the Mac, and it does not
replace **Review & Export**. A model without vision receives a short text
answer instead of the image.

## Why a tool may be unavailable

A tool can be absent because no workspace is selected, the current model has no
tool-calling support, its tool tier is intentionally constrained, no matching
skill is installed, no worker is configured, or the custom profile did not
include that capability. Studio VM tools exist only in Studio sessions, and
only after Studio is enabled and installed in Settings. A tool being implemented
by TurboCode does not mean it is automatically exposed to every model session.
