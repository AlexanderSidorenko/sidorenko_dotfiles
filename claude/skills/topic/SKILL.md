---
name: topic
description: Set, show or clear what this Claude conversation is about — one to three words shown as its tmux tab name and in front of its title in the Claude app. Use when the user types "/topic <words>", says "call this session X", "name this tab X", "rename this conversation to X", or asks what the current topic is. Claude also names topics on its own (global CLAUDE.md); this is the user's way to set one and pin it.
---

# topic

With the user's words, verbatim:

```sh
cc-session topic --user <words>
```

`--user` pins it: Claude's own later `cc-session topic` calls leave a pinned
topic alone, so only the user changes it again.

- No words: run `cc-session topic` and report what it prints.
- "Drop the topic" / "clear it": `cc-session topic --clear`.

The tab renames at once. When the user typed `/topic <words>`, the prompt hook
has already applied it, conversation title included; when they asked in words,
the title — what the Claude app lists — catches up at their next message,
because only a hook can retitle a conversation. Confirm in one line and stop;
no other work.

`cc-session` refuses a topic with characters a tab name cannot carry, or longer
than 32 characters. Pass its message on rather than reshaping the user's words
yourself.
