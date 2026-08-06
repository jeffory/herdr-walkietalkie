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

- `~/.local/bin/wt` - symlink to the plugin's `wt` script (skipped if a `wt` already exists there)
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
    ./wt install            # symlinks wt into ~/.local/bin and installs the
                            # instruction block for Claude (skill), OpenCode
                            # (global AGENTS.md) and Antigravity (GEMINI.md)
    ./wt install status     # per-agent integration status, herdr-style
    ./wt uninstall all      # removes everything it installed

Requires `herdr` and `jq`; session verbs need to run inside a Herdr pane
(`HERDR_ENV=1`). Integrations are marker-delimited blocks, replaced in place
on upgrade - your own memory-file content is untouched.

## Usage

    wt delegate opencode "implement the parser per docs/spec.md"
    wt status                     # id, agent, state, result present
    wt peek opencode              # glance at recent worker output
    wt wait t1                    # block until settled, print the result
    wt answer opencode "yes, use sqlite"   # unblock a worker asking a question
    wt cancel t1                  # interrupt a runaway worker
    wt delegate claude "review the uncommitted diff" --dispose
    wt delegate coding "fix the failing tests" --worktree   # isolated git worktree
    wt release opencode && wt clean

Optional `.wt.conf` maps difficulty tiers to agents/models so the
orchestrator can pick by task complexity (see `.wt.conf.example`):

    reasoning = claude --model opus
    coding    = opencode --model kimi-k2

## Example

You rarely run `wt` yourself - your agents do. With the integrations
installed, just ask whichever agent you're talking to, e.g. in Claude Code:

> Plan the CSV export feature, then delegate the implementation to opencode
> with wt in a worktree. While it works, keep designing the tests. When it
> finishes, review its branch and merge if it's good.

or from OpenCode:

> Use wt to spawn a claude reviewer for the current diff and address
> whatever it finds.
