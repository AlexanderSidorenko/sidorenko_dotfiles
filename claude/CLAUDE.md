# Global Claude Code instructions

Tracked in sidorenko_dotfiles and symlinked to `~/.claude/CLAUDE.md`; applies
to every project on every machine. Machine-specific instructions do NOT belong
here — they go in `~/.claude/CLAUDE.machine.md` (untracked), imported at the
bottom of this file.

## Git: commit as you go, push every commit

Before starting work in a repo, fetch the remote(s) and rebase if behind.

Commit as you see fit while you work, without asking: each step that is
complete and works on its own is a commit. I drop in between other things
and read what is pushed, so work left in a working tree is work I cannot
see.

Push every commit as soon as it is made, without asking, when its branch
already has an upstream: a commit left unpushed strands the work on one
machine. When a remote is unreachable, push to the others, say which one
failed, and push to it once it is back. A repo's or a skill's own
instructions may keep a branch local; for that branch, they win.

A branch with no upstream yet (one you created) is committed to freely, but
ask me before its first push: creating a branch on a remote is mine to
decide.

A push that rewrites remote history (a force-push) is often fine, but ask me
first, every time, for that push.

## Git: commit by checking out the branch, never with plumbing

To put a commit on a branch, check that branch out and run `git commit`. Carry
dirty state across the switch with an explicit `git stash push` /
`git stash pop --index`.

Never author a commit with plumbing (`git commit-tree`, `git hash-object` +
`git update-ref`, `git branch -f`), and never from a path that leaves the working
tree on a different branch than the one receiving the commit. Hooks do not run,
so message and content guards silently stop applying; the committed content never
lands in the working tree, so anything reading files rather than git sees no
change at all; and a branch moves with nothing in `HEAD`'s reflog to show it.

## Clipboard

To put text on the user's local clipboard, pipe it to
`~/.sidorenko_dotfiles/bin/clip`:

```sh
clip < file.md          # on PATH in interactive shells
~/.sidorenko_dotfiles/bin/clip < file.md   # full path is safer from agents
```

It picks the right transport automatically: inside tmux it uses
`tmux load-buffer -w` (tmux emits OSC 52 on the attached client's tty),
otherwise it emits OSC 52 itself. Both work even when stdout is not a
terminal, so it works from Claude Code's Bash tool.

When the user asks for "copyable" text (e.g. a drafted PR comment), write it
to a file and run `clip` on the file — text rendered in the terminal picks up
the CLI's left margin and is not cleanly copyable.

The **clip skill** has the full procedure plus destination-aware formatting
(slack, confluence, jira, plain) — use it whenever copying for a named
destination.

## Conversation topic and turn state

My Claude conversations run side by side, as tmux tabs and as a list in the
Claude app, and I tell them apart by a short topic. Once it is clear what this
conversation is about, run `cc-session topic <1-3 words>` (dotfiles `bin/`), in
my shorthand: lowercase, like `deadhand prod` or `tmux restore`. Run it again
when the work moves to a different thread, not for a detour. When it says I set
the topic myself, leave it. Subagents and forks don't; the conversation that
talks to me does.

## Machine-local instructions

Imported if present on this machine (a missing import is silently skipped):

@~/.claude/CLAUDE.machine.md
