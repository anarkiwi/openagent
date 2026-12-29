# Container

`run.sh` builds the session image and runs two kinds of container on the host whose
docker daemon it talks to.

| Container | Image | Lifetime |
| --- | --- | --- |
| `openagent-ollama` | `ollama/ollama`, pinned in `Dockerfile.ollama` | one per host, shared by all sessions, stopped when the last one exits |
| `openagent-<host>-<dir>` | `Dockerfile.opencode` | one per session, `--rm` |

They share the user-defined docker network `openagent`; the session reaches the
server as `http://openagent-ollama:11434` and the server publishes no host
port.

## Host

The host is the docker daemon's name (`docker info`, overridable with
`OPENAGENT_HOST`), not `hostname`, so a `run.sh` started inside another
container still picks up the right `hosts/<host>.sh`. That file is sourced
before `run.sh` applies its defaults, so it sets its own with `${VAR:-value}`
and the caller's environment still wins over both. It may also append flags to
`HOST_DOCKER_ARGS` (session) or `OLLAMA_DOCKER_ARGS`
(server). Each host file sets the model, its window and KV cache type, the
output reserve and thinking effort for its GPU, and gives the server
`--gpus all`; the Ollama image carries its own CUDA runtime, so only the
host's `nvidia-container-toolkit` is required.

| Host | GPU | Model | Context | KV cache |
| --- | --- | --- | --- | --- |
| hovercraft | RTX 5090 | `qwen3.8:27b` | 256K (trained) | `q8_0` |
| other | none | `qwen3:4b` | 192K | `q8_0` |
| other | none | `qwen3:4b` | 32K | `f16` |

On hovercraft the whole of `qwen3.8:27b` and its full 256K window fit in the
5090's 32GB, because qwen3.8's KV cache covers only its full-attention layers.
That tag's default sampling (temperature 1.0, top_p 0.95, top_k 20) is the one
Qwen evaluates agentic coding with, so no separate coding tag is needed. Its
multi-token prediction draft is dropped unless `OPENAGENT_DRAFT` is set (see
below).
CUDA graphs are left on; set `GGML_CUDA_DISABLE_GRAPHS=1` to disable them on the
server if they hang it.

defroster runs the same model for its quality, not its speed: the weights
alone exceed the 5080's 16GB, so Ollama places the layers that do not fit, and
their KV cache, in host memory, where they run on the CPU. A larger window
moves more of the model off the GPU, so defroster takes half the trained
window. Smaller models that fit entirely (such as `qwen3.5:9b`) are faster but
markedly weaker agents.

## Ollama server

Runs with `HOME` and `OLLAMA_MODELS` under `/scratch/ollama` (`OLLAMA_DIR`),
as the owner of `/scratch/ollama/models` whichever identity starts it. Ollama
creates some of the store (`manifests-v2`, its metadata cache) with fixed
owner-only modes, so a single writing identity is what keeps it usable from
every account. Settings:

| Variable | Default | Notes |
| --- | --- | --- |
| `OLLAMA_CONTEXT_LENGTH` | `196608` | context the server evaluates, capped at the model's trained context; opencode's limits follow it |
| `OLLAMA_KEEP_ALIVE` | `-1` | how long an idle model stays loaded; `-1` keeps it until the server stops with the host's last session |
| `OLLAMA_NOPRUNE` | `1` | the store is shared across hosts, so a starting server must not delete blobs another host is still downloading |
| `OLLAMA_KV_CACHE_TYPE` | `q8_0` | halves the KV cache relative to `f16`, for a longer context in the same memory |
| `OLLAMA_FLASH_ATTENTION` | `1` | required by a quantized KV cache; `0` turns it off |
| `OLLAMA_NO_CLOUD` | `1` | local models only |

The server is replaced only when its image or run arguments change: a hash of
both is stored in the `openagent.spec` label and compared on every run, so a
routine start never interrupts the host's other sessions, and a stopped server
with the same hash is restarted rather than recreated.

The server runs only while the host has sessions. When a session exits,
`run.sh` stops the server unless another session container on the `openagent`
network is created or running. Starting the server through to creating the
session container, and that check, hold `flock` on
`/scratch/ollama/.<server>-<host>.lock`, so a session still starting is never
missed. The server keeps `--restart unless-stopped`, so one that was running
when the host rebooted comes back and runs until the next session exits.

Model pulls take an `flock` on `/scratch/ollama/.pull.lock`, so hosts starting
together download a model once.

The session model is served as a copy created once, under the same lock, from
the model's Modelfile and sharing its weight blobs, without what a session does
not need: unless `OPENAGENT_VISION` is set, its vision projector (`-text`), and
unless `OPENAGENT_DRAFT` is set, its multi-token prediction draft (`-nodraft`,
by `draft_num_predict 0`), so `qwen3.8:27b` runs as `qwen3.8:27b-text-nodraft`.
Both would otherwise hold VRAM that Ollama can give to model layers instead.

## opencode session

`opencode` is pinned in `package.json`/`package-lock.json` (tracked by
dependabot) and installed in a `node` build stage; only its standalone binary
reaches the runtime image.

At start the entrypoint runs `opencode-config`, which asks the server for its
models (`/api/tags`, `/api/show`) and writes `~/.config/opencode/opencode.json`
with an `@ai-sdk/openai-compatible` provider holding every model whose
capabilities include `tools`. Each model's context limit is the smaller of its
trained context and `OLLAMA_CONTEXT_LENGTH`, with `OPENAGENT_OUTPUT_LIMIT`
(default `32768`), or a quarter of the context if smaller, reserved for output,
so opencode compacts before a request outgrows what the server evaluates.
Thinking models are marked `interleaved` with field `reasoning`: opencode
otherwise returns earlier reasoning as `reasoning_content`, which Ollama's `/v1`
endpoint ignores, so templates that keep the thinking of the current agent turn
(qwen3.5 onward) would see every earlier step with an empty think block.
Thinking models that name their levels (`/api/show` `thinking.values`, such as
qwen3.8's `low`, `medium`, `xhigh`) get one opencode variant per level, sent as
`reasoning_effort`, and default to `OPENAGENT_THINK` (default `xhigh`) where the
model has that level; the server silently ignores a level a model lacks.
Models with the `vision` capability are marked as taking image attachments. The
session refuses to start if `OPENAGENT_MODEL` is not among them.

The guards, `agent-wait`, `pr-wait` and opencode's global instructions and guards plugin
come from the `ghcr.io/anarkiwi/agent-guards` image named in
`Dockerfile.opencode` (see agent-guards' `docs/clients.md`):

| Path | Content |
| --- | --- |
| `/usr/local/lib/agent-guards/` | the guards, run on `/usr/bin/python3` so the session venv never shadows `pygments` |
| `/usr/local/bin/pr-wait` | waits for a PR's checks and optionally merges it |
| `/usr/local/bin/agent-wait` | the registered waiters: PRs, CI runs, published packages, processes, logged commands |
| `~/.config/opencode/AGENTS.md` | the directives, rendered for opencode |
| `~/.config/opencode/plugins/guards.js` | the plugin: runs the `SessionStart` guards at startup and the `PreToolUse` guards before each `bash`, `write` and `edit` call; a denial aborts the call with its reason |
| `~/.config/opencode/plugins/policy.json` | which guard runs on which tool, read by the plugin; opencode loads only `*.js` and `*.ts` from `plugins/` |

opencode installs `@opencode-ai/plugin` into its global config directory on
startup when a plugin is present and `node_modules` is not, so the image ships
the version matching `opencode-ai` there and a session never waits on the npm
registry. The npm overrides keep the plugin and SDK's transitive dependencies
on patched releases. Review them when updating the client and remove each
override once the upstream pin includes the fix. The distribution build
checks that the plugin schema and SDK client work with the installed packages.

The TUI and `opencode run` start with `--auto`, so permission requests (such as
reaching outside the working directory, or reading a `.env` file) are approved
without a prompt unless a rule denies them; the guards still veto calls. Other
subcommands do not accept the flag and are passed through unchanged.

The session runs as the invoking identity (UID, `sw` group, home path), which
must be one of `OPENAGENT_USERS` (default `claude ansible openagent`): accounts
with the same UID on every host and `sw` as primary group. It uses umask `002`
and mounts the working directory, the docker socket and, where present, each of
`OPENAGENT_MOUNTS` (whitespace-separated host paths mounted at the same path,
default `/scratch/openagent /scratch/tmp /scratch/datasets`; settable in a host
file), `~/.gitconfig`, `~/.config/gh`, `~/.ssh` (read-only, with a
writable `known_hosts.d`), `/etc/pip.conf` and the apt proxy config.
`GH_TOKEN` is passed through when set, as it is for the `openagent` identity,
whose GitHub token comes from its shell environment rather than `gh` login
state. Its `/tmp`
is `/scratch/tmp/<name>`, emptied at start apart from `/tmp/venv`. Session
state is discarded on exit.

`/tmp/venv` holds writable packages for the session name. Its site-packages
take precedence over the read-only scientific and linting packages in
`/opt/agent-venv`. The image checks imports at build time and the entrypoint
repairs stale Python links without deleting other project packages.

## Image reuse

The launcher tags each user's image as `openagent:local-<uid>` unless `IMAGE`
is set. It keys reuse on the Dockerfile, context inputs, platform and build
arguments. Sessions use the immutable image ID. The host refreshes upstream
images when the cached build reaches `AGENT_REFRESH_HOURS` (default 24).
Set it to 0 to build on every launch, or use `AGENT_REBUILD=1` once.
`AGENT_TIMING=1` prints phase durations in the launcher and entrypoint.

The default build produces both the Ubuntu 26.04 toolchain and OpenCode
locally. `AGENT_BASE` and `OPENCODE_DIST` accept registry references pinned
by index digest. The former supplies the shared agent toolchain. The latter
supplies the standalone client and its locked plugin dependencies. Update
that override with the package lock or unset it to build locally.
The OpenCode distribution workflow publishes the index on main and records
the digest in its summary. Pulling a private index needs GHCR access.

## Remote builder

`run.sh` hands the session the identity's remote buildx builder, `finf-build`
unless `AGENT_BUILDER` (environment or `hosts/<hostname>.sh`) names another, an
empty value passing none. It runs agent-guards' `fleet/builder.py` from the
image it has just built (0.23.0 or later), which passes in the builder
definition, its TLS directories, the client key's group and each endpoint's
address as the host resolves it; the entrypoint writes the definition into the
container's buildx state. An identity or image without it is unaffected.

The default builder is unchanged: build on the remote one with

    docker buildx build --builder finf-build ...

or set `BUILDX_BUILDER=finf-build`. A result is loaded into the host daemon
only with `--load`. `test/builder.sh` checks the hand-off.

## Test

`OPENAGENT_DRY_RUN=1 ./run.sh` prints the resolved settings and exits without
building or running anything. `test/hosts.sh` uses it to check that precedence
for the files in `hosts/`.

`test/bench.sh MODEL@CTX ...` loads each model at that context on the host's
running server (`OLLAMA_NAME`) and prints its resident size, the share of it
in VRAM, and its prefill and decode rates, for choosing a host file's
settings.

`OLLAMA_DEBUG_LOG_REQUESTS=1 ./run.sh` starts the server with Ollama's request
logging, which keeps every inference request body under the server
container's `/tmp/ollama-request-logs-*`; `docker cp` retrieves them once the
server has stopped.

`test/e2e.sh` runs `run.sh` against a small model on a CPU-only server under a
throwaway scratch directory, has it call a tool, checks the reply, and checks
from the logged requests that the reasoning behind the tool call was sent back
in the `reasoning` field, and checks that the server stopped when the session
exited; CI runs it on every push.
