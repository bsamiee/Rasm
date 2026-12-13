---
name: refine
description: "Use when the owner asks to refine guidance (a doc, skill, or memory) from code rebuilt against it, for a language, a principle, or a package, covering guidance sets, focus, files, concurrent rounds, outside edits, and results"
argument-hint: "[guidance] [focus]"
---

# [DELEGATE_REFINE]

Workflow `delegate:refine-round` tests guidance on live code: per file a writer rebuilds for one focus and an adversary rebuilds further, Claude, Codex, and Antigravity trace each shortfall to the instruction line behind it, and one lander edits the guidance and the code. This session chooses each round's `{ guidance, files, focus }` and lands what rounds return.

## [01]-[GUIDANCE]

- Guidance holds every file the lander edits: the docs, skill folders, and memory files whose purpose covers the focus
- Each file states its purpose in its opening, a skill in its description and a doc in its title and first paragraph, with commit subjects behind it
- Guidance with different purposes takes separate rounds: an inventory of package members and a guide to code forms each get their own
- One round's guidance stays small enough for its lander to read whole beside every file

## [02]-[FOCUS]

- Focus is one sentence in the owner's words naming the principle the code moves toward
- Principles include fewer declared shapes, no deciding strings, one package at full depth, and its newest members
- Owner corrections and the code history name the defects a focus targets, and the focus serves each guidance file's purpose

## [03]-[FILES]

- Files are five to seven sources the focus reaches most today, each read whole by every reviewer
- Lanes share no export, so writers never meet in one consumer, and no other session edits a file during the round

## [04]-[ROUNDS]

- Rounds over disjoint guidance and disjoint files run at once, each as its own workflow
- Guidance shared by concurrent rounds stays out of all of them, and their `outside` edits reach it
- Focuses over one guidance set run in sequence, each reading what the last one landed
- Checkouts ahead of the installed plugin run the workflow by `scriptPath` from the plugin's `workflows/` folder

## [05]-[RESULTS]

- `outside` holds exact edits to files no round owned, such as shared skills, project instructions, and memory
- Outside edits merge across rounds and land after every round ends
- Edits to the owner's own instruction files outside the project go to the owner as proposals
- Code and guidance commit apart, each by exact path, as other sessions edit the same tree
- Per-file scores from each reviewer and the adversary form the reply's table, and files below 9 start the next round
