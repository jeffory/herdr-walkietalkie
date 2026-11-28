# herdr walkie talkie

`wt` - token-efficient cross-agent delegation inside a [Herdr](https://herdr.dev) session.

Whoever runs first is the orchestrator; helpers (Claude Code, OpenCode,
Antigravity, …) are spawned on demand, each in its own labeled tab - or an
isolated git worktree with `--worktree`. Tasks and results travel as files
under `.wt/`, so long content costs the sender and receiver almost no
context tokens.

## What install touches

Herdr plugins run unsandboxed ([trust model](https://herdr.dev/docs/plugins/#trust-and-security)).
Installing this plugin (its build step runs `./wt install`) writes exactly:

- `wt`, placed **next to your `herdr` binary** - `wt` is useless without `herdr`, so that directory is already on your PATH, which avoids the macOS problem that `~/.local/bin` is off the default PATH and `/usr/local/bin` usually needs `sudo` to create. It resolves `HERDR_BIN_PATH`, then `command -v herdr`, then probes `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, taking the first writable one and falling back to `~/.local/bin`. Override with `WT_BIN_DIR=/some/dir`. An unrelated `wt` already in that directory is left alone. Stale copies wt previously installed in the other candidate directories are removed, so nothing shadows the fresh one.
  Installed as a **copy** by default - a plugin's build step runs in a staging checkout that Herdr relocates afterwards, so a symlink made there would dangle. It becomes a symlink when Herdr supplies `HERDR_PLUGIN_ROOT` (runtime actions), or when you set `WT_LINK=1`, which is what you want for a dev checkout.
- `~/.claude/skills/wt/SKILL.md` - Claude Code skill (file is created/overwritten, nothing else in `~/.claude` is touched)
- `~/.config/opencode/AGENTS.md` - appends a marker-delimited block (`<!-- wt:integration vN -->` … `<!-- /wt:integration -->`); your existing content is preserved
- `~/.gemini/GEMINI.md` - same marker-delimited block

Upgrades replace only the marked blocks. `wt uninstall all` removes all of the
above and nothing else. At runtime, `wt` additionally creates `.wt/`
(gitignored) in whatever project directory you delegate from.

## Install

As a Herdr plugin (recommended - the install build step runs `./wt install`):

    herdr plugin install jeffory/herdr-walkietalkie   # from GitHub
    herdr plugin link /path/to/herdr-walkietalkie     # local checkout (then run ./wt install once)

Plugin actions: `jeffory.walkietalkie.install-integrations`, `.integration-status`,
`.uninstall-integrations` (see https://herdr.dev/docs/plugins/). Note
`herdr plugin uninstall` does not remove the agent integrations - run
`wt uninstall all` first.

Or manually:

    git clone https://github.com/jeffory/herdr-walkietalkie && cd herdr-walkietalkie
    ./wt install            # puts wt next to your herdr binary (WT_LINK=1 to
                            # symlink instead of copy, WT_BIN_DIR to choose the
                            # directory) and installs the instruction block for
                            # Claude (skill), OpenCode (global AGENTS.md) and
                            # Antigravity (GEMINI.md)
    ./wt install status     # per-agent integration status, herdr-style
    ./wt uninstall all      # removes everything it installed

Co-locating with `herdr` means PATH normally just works. If wt has to fall back
to `~/.local/bin` - which is not on macOS's default `PATH` - it says so, and the
fix is `export PATH="$HOME/.local/bin:$PATH"` in your shell rc. If your `herdr`
came from Homebrew, `wt` lands in the Homebrew prefix; that works, though
`brew doctor` may list it as an unbrewed file. Use `WT_BIN_DIR` to put it
elsewhere.

Requires `herdr` and `jq`; session verbs need to run inside a Herdr pane
(`HERDR_ENV=1`). Integrations are marker-delimited blocks, replaced in place
on upgrade - your own memory-file content is untouched.

## Usage

    wt delegate opencode "implement the parser per docs/spec.md"
    wt delegate claude "audit the auth flow" --model opus   # pick the model
    wt status                     # id, agent, state, result present
    wt peek opencode              # glance at recent worker output
    wt wait t1                    # block until settled, print the result
    wt wait --any                 # block until whichever worker lands first
    wt answer opencode "yes, use sqlite"   # unblock a worker asking a question
    wt cancel t1                  # interrupt a runaway worker
    wt delegate claude "review the uncommitted diff" --dispose
    wt delegate coding "fix the failing tests" --worktree   # isolated git worktree
    wt release opencode && wt clean

Optional `.wt.conf` maps difficulty tiers to agents/models so the
orchestrator can pick by task complexity (see `.wt.conf.example`):

    reasoning = claude --model opus
    coding    = opencode --model kimi-k2

`--model m` on `delegate` names a model for one worker, and replaces the one
its tier sets rather than adding a second `--model` to the agent's command
line (only the long form is recognised — a tier written with `-m` keeps it).
The model is part of a worker's identity for pooling: a request for a
different model gets its own worker instead of reusing a mismatched one. A
worker that is already running cannot change model, so `--model` alongside an
explicit `--name` that resolves to a live worker is ignored, with a warning.

### OpenCode 2.x

OpenCode 2's TUI refuses `--model` and `--agent`, and by default attaches every
pane to one shared background service. So when `opencode --version` reports 2
or later, `wt delegate` makes the worker's session first
(`opencode api --standalone session.create`, run from `/tmp`), putting the
model (`provider/id`, optionally `#variant`) and agent there, then starts the
full TUI as `opencode --standalone -s <session>`. Every v2 launch is
`--standalone`: a private server per worker, never a shared one. `--model`/`-m`
(from `--model` or a tier; on 2.x it must be `provider/model`, e.g.
`opencode-go/kimi-k2`, or wt refuses it — a bare `kimi-k2` is a 1.x spelling) and `--agent` are taken out of the launch args; the
rest pass through. A typed `-s`/`--session`/`-c`/`--continue` opens on that
session's own model, so combining one with a model or agent is refused; alone
it skips `session.create`. If `session.create` fails, wt prints opencode's
message and starts nothing. wt waits (up to `WT_READY_TIMEOUT`, default 90 s)
for the footer `ctrl+p commands` and a prompt box (the `┃` lines above the last
`╹▀▀▀` border) naming `<Agent> · <model>` with no `(unavailable)` before the
first prompt. If that never happens wt prompts nothing (v2 would keep the text
in the composer), says why, and leaves the pane and record for `wt clean`. Busy state comes from herdr's
OpenCode integration, as for any agent. OpenCode 1.x keeps its bare launch and
`--model`.

## Knowing when a worker is done

Nothing wakes an idle orchestrator, so a worker that finishes after the
orchestrator's turn ended is invisible — the result just sits in `.wt/results/`.
Two things push against that. `wt delegate` tells the worker to finish by
running `herdr agent prompt <your pane> "wt: t3 finished — run: wt result t3"
&& sleep 1 && herdr agent send-keys <your pane> enter`, which prompts the
delegating pane directly; it is skipped when that pane is not itself an agent,
so a human at a shell never gets it typed at them. The trailing Enter is not
belt-and-braces: `herdr agent prompt` often types the text into the target and
never submits it, leaving the message in an input box where it looks delivered
but isn't. `wt answer` presses Enter for the same reason, so an answer can't
sit unsent in a blocked worker's prompt. If you drive `herdr agent prompt`
yourself, do the same. And the
instruction block tells orchestrators not to end a turn with a delegation
unsettled, and to run `wt status` at the start of any turn with work
outstanding. The ping is best effort — a worker that won't shell out just skips
it — so `wt wait` and `wt status` remain the reliable path.

Workers also settle without ever writing a result, having done the work and
merely narrated it. That evidence lives in the terminal and dies with the tab,
so `wt wait` scrapes it into the result file before giving up, marks the
delegation `salvaged`, and exits non-zero; the tab is left open even under
`--dispose`. `wt status` shows `salvaged` rather than `yes`, and `wt result`
says so on stderr, because a transcript tail is evidence of what happened, not
the deliverable — read it to decide what went wrong, then usually re-delegate.
This only works while you are waiting: a worker shown as `gone` with no result
took its transcript with it.

Waiting on one id at a time wastes the whole point of fanning work out, so
`wt wait --any` blocks until whichever delegation lands first, naming it on
stderr and printing its result on stdout. Loop on it until it reports nothing
outstanding. A delegation stays outstanding until a wait has actually handed it
to you — not merely until its result file exists — so a worker that finishes
while you are reading the previous result is never skipped. Since
`herdr agent wait` takes a single target there is nothing to multiplex against,
so this polls the mailbox; it gives up rather than hang once none of the
workers is `working`, printing what each one is doing instead, because a
`blocked` worker wants `wt answer` and a settled one wants `wt wait <id>`,
the form that salvages.

## Example

You rarely run `wt` yourself - your agents do. With the integrations
installed, just ask whichever agent you're talking to, e.g. in Claude Code:

> Plan the CSV export feature, then delegate the implementation to opencode
> with wt in a worktree. While it works, keep designing the tests. When it
> finishes, review its branch and merge if it's good.

or from OpenCode:

> Use wt to spawn a claude reviewer for the current diff and address
> whatever it finds.

## Tests

    test/run.sh

Needs only bash, git and jq — `herdr` is stubbed, so no session is required.
Takes about a minute: the waiting paths are polled in real time rather than
faked, so those cases cost wall-clock.
`delegate_test.sh` checks what reaches `herdr agent start` and how workers are
pooled; `install_test.sh` checks where wt lands on PATH, that a plugin-store
install survives Herdr relocating its build checkout, and that an unrelated
`wt` is never clobbered. The install suite pins `HOME`, `PATH` and
`WT_BIN_PROBE` inside its sandbox and asserts the caller's own `wt` is
untouched — without that, its pruning and uninstall cases delete your install.
