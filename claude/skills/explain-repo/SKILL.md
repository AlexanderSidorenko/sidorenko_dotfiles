---
name: explain-repo
description: Explain a codebase on a branch of its own — a project summary, its architecture and a reading guide, plus every line of a part the user names annotated in place. Use when the user says "/explain-repo", "explain this repo to me", "walk me through component X", "annotate folder Y line by line", "help me understand this codebase". Not for a quick question about one function, answered in chat, nor for docs meant to be merged.
---

# Explain a repository

The user learns a codebase by reading it, annotated, on a branch they can
come back to. The invocation names a scope at a high level ("component X",
"folder Y"). It may also say what the user already knows ("I know Rust"),
or ask for a worktree. There are three deliverables:

1. an `explain/<scope>` branch, which only adds comments to the code;
2. every line of the scope annotated with marked comments, each concept
   introduced where it first comes up;
3. `EXPLAINED.md` at the branch's root: summary, architecture, reading
   guide and concept index. Give it in chat too, in full.

`explain-check` below means `scripts/explain-check` in this skill's
directory. Call it by its absolute path from the repository's root.

## 1. Scope

Look around first (the layout, a grep for the component's name) and turn
the scope into whole files. The branch name needs it, and the checks work
on whole files. When the component also owns a few functions inside a file
that is mostly about other things, don't annotate that file. Explain those
functions in EXPLAINED.md's "Where the scope fits", with links.

`<scope>` is a short kebab slug of what is explained (`explain/train`,
`explain/src-parser`). If the name is taken, add `-2`.

## 2. Branch

Explain the commit that is checked out, or the ref the invocation names.
Don't fetch or rebase first: the user wants their code explained, and
moving their branch is not part of that.

By default, switch this clone:

```sh
git stash push -u -m "explain-repo: before explain/<scope>"   # only if dirty
git rev-parse stash@{0}       # the stash's id, if you stashed
git switch -c explain/<scope>
git rev-parse --short HEAD    # the base
```

Stash a dirty tree first. Otherwise the user's edits ride into the
annotated files, and the explanation describes code that was never
committed. Note three things for the end:

- the branch you left;
- the stash's id: `stash@{0}` moves when the user stashes again;
- the base, which EXPLAINED.md and `pure` need.

With a worktree ("in a worktree", "leave my checkout alone"), there is
nothing to stash:

```sh
git worktree add -b explain/<scope> ../<repo>-explain-<scope> HEAD
```

Invoking this skill is the request to commit on the explain branch, and
only there. Commit as you go so the work survives a compacted context.
Never push it, whatever the repository's push policy says: the branch is
the user's reading aid, not the project's work. Push only when asked.

## 3. Read

- Read the whole repository when it is small, up to about 5,000 lines.
  When it is bigger, read the docs, build manifests, entry points and
  layout, plus everything the scope calls or is called by. EXPLAINED.md
  says what you only skimmed.
- Run `git log` on the scope's files. Commit messages hold much of the
  *why* that code doesn't.
- Read every line of the scope before writing a comment. A file's first
  comment often depends on what its last function does.

## 4. Plan the reading order before annotating

The reading guide is delivered last, but plan it first. "Where a concept
first comes up" means first in the order the user reads. Annotate files in
that order, so each concept is introduced before anything relies on it.

The guide covers more than the annotated files. Start with the docs that
set out the project's vocabulary. Then start where execution or a caller
starts: the entry point, the public interface. Next come the types the
rest is built on, then the main path. Leave tests, error plumbing and
helpers for last.

Write EXPLAINED.md's skeleton with this order now, and commit it as
`Start EXPLAINED.md for <scope>`. If the context is compacted, it records
where you are.

## 5. Annotate

**Marker.** Write every added comment line in the file's own comment
syntax, followed by `▸`: `// ▸`, `# ▸`, `-- ▸`, and `/* ▸ … */` where the
language has no line comment. Mark every line of a multi-line comment.
That marker separates your comments from the author's, and the checks key
on it.

**Density.** Comment every line, or every group of up to five lines that
does one thing. A blank line ends a group. A single statement longer than
five lines takes a second note partway through, on what that part does.
Put a comment above its group, indented with it, and wrap it at the width
of the author's comments (80 if they have none). A short note on a single
line may trail it instead.

**Content.** Say what the line does in the context of the whole, and why:
the constraint it meets, what breaks without it, the alternative it avoids.
Don't restate the syntax.

```
BAD   # ▸ Increment the retry counter.
GOOD  # ▸ Counts attempts, so the loop below gives up after three: the
      # ▸ forge rate-limits a client that keeps retrying.
```

- When the why comes from a commit message, cite its short hash.
- When you are inferring it, say "probably".
- Refer to other code by name, not by line number: line numbers move as
  comments are added.

**Concepts.** Introduce a concept the first time it appears in reading
order, right there:
`▸ Concept: <name> — <what it is, in one to three sentences>`.
Then explain the line itself. Later uses rely on the name and never
redefine it.

- Name a concept as the code spells it, in backticks (`` `Option` ``), and
  a plain idea plainly (fast-forward).
- Concepts include:
  - language features;
  - library and framework APIs;
  - protocols and formats;
  - OS and hardware mechanisms;
  - domain terms;
  - the project's own abstractions and idioms.
- Write for a working programmer who is new to this language and this
  project, unless the user said what they know.
- From the second file on, first run `explain-check concepts` on the files
  already done. It lists what has been introduced.

**Leave the code alone.** Don't edit, reformat or fix anything, and add no
blank lines.
- Keep the author's comments. Explain one only when it is cryptic.
- A concept the author's comment mentions first is introduced in your
  comment just above it.
- Mark a suspected bug as `▸ Suspect: …`, and do the same for an author's
  comment that the code contradicts. List each one in EXPLAINED.md; the
  user decides what to do with them.

**Placement.** Doc comments and attributes belong to the item below them.
Put your comment above the whole doc-and-attribute block, as a plain
comment: `//`, not `///` or `/** */`, and never a docstring. Doc syntax
changes the generated docs, and fails to compile when no item follows it.

Never put a comment inside or between these; it changes what the code
does:

- a string literal, heredoc, raw string or template: the comment becomes
  part of its text;
- the lines of a statement continued with `\` (shell, Makefile, C macros):
  the comment ends the statement there;
- a directive and the line it governs (`eslint-disable-next-line`,
  `@ts-expect-error`, `//go:build`, `# shellcheck disable=`): the directive
  would govern the comment instead;
- the lines that must come first in a file: `#!` and encoding lines.

**Not line by line:** generated files, lockfiles, vendored code, and data
that cannot hold comments (JSON). Explain those in EXPLAINED.md.

**After each file**, in this order:

1. `explain-check gaps <file>`: fill what it lists.
2. `explain-check pure <base>`.
3. Run the project's formatter, and its quick build or lint if it has one.
   They catch what `pure` cannot see, such as a comment inside a string. A
   formatter re-padding the space before a trailing comment is fine;
   `pure` says whether it touched anything else.
4. Commit that file alone, staged by path, as `Explain <path>`. Fold a
   later fix to it into that commit, so each file stays one commit.

## 6. Check the whole scope

```sh
explain-check gaps <scope paths>       # code no ▸ comment covers
explain-check pure <base>              # nothing but ▸ comments changed
explain-check concepts <scope paths>   # the concept index; duplicates fail
```

- `gaps`: fill every run it lists. A table of data explained as a whole
  above it may stay. When the user asks for a lighter pass, `--max N`
  widens the groups.
- `pure`: anything it lists is a code change. Undo it.
- `concepts`: keep the first introduction, and turn any later one into a
  plain use of the name.

## 7. EXPLAINED.md, then the chat

```markdown
# <Project>, explained

<repo> at <base> (from <branch>). Annotated: <scope paths>. Every comment
starting with ▸ was added for this explanation.

## What it is            purpose, who uses it, how it runs
## Architecture          the components, what each owns, how control and
                         data flow on the main path; an ASCII diagram once
                         the flow has more than three hops
## Where the scope fits  what it does for the whole, what it relies on,
                         and the component's code outside the annotated files
## Reading guide         numbered; per file: path, why read it now, what
                         to look for; mark the annotated files
## Concepts              from `explain-check concepts`: name → path:line
## Looked odd            each ▸ Suspect, as an observation
## Read lightly          what was skimmed rather than read
```

Link files as `path:line`, and generate the concept index last, once
every line number has stopped moving. Commit it as
`Explain <scope>: overview and reading guide`, then run the three checks
once more.

Post EXPLAINED.md in chat in full, followed by:
- the branch and its base;
- how to get back: `git switch <branch you left>`, plus
  `git stash apply --index <stash id>` and then dropping that entry if you
  stashed. For a worktree, give its path, and `git worktree remove` for
  when the user is done with it.
