---
name: refine
description: "Use when the owner asks to refine guidance (a doc, skill, or memory) from code rebuilt against it, for a language, a principle, or a package, covering guidance sets, focus, files, base commits, concurrent rounds, outside edits, and results"
argument-hint: "[guidance] [focus]"
---

# [DELEGATE_REFINE]

Workflow `delegate:refine-round` tests guidance on live code: per file a writer rebuilds for one focus and an adversary rebuilds further, Claude, Codex, and Antigravity trace each shortfall to the instruction line behind it, then one agent edits the guidance while per file a fixer and an adversary rebuild each code defect. This session chooses each round's `{ guidance, files, focus, base }` and commits what rounds return.

## [01]-[GUIDANCE]

- Guidance holds every file the round edits: the docs, skill folders, and memory files with a purpose covering the focus
- Each file states its purpose in its opening, a skill in its description and a doc in its title and first paragraph, with commit subjects behind it
- Guidance with different purposes takes separate rounds: an inventory of package members and a guide to code forms each get their own
- One round's guidance stays small enough for one agent to read whole beside every file

## [02]-[FOCUS]

- Focus is one sentence in the owner's words naming the principle the code moves toward
- Principles include fewer declared shapes, no deciding strings, one package at full depth, and its newest members
- Owner corrections and the code history name the defects a focus targets, and the focus serves each guidance file's purpose

## [03]-[FILES]

- Files are five to seven sources the focus reaches most today, each read whole by every reviewer
- Files share no export, so writers never meet in one consumer
- `base` is `git rev-parse HEAD` at launch, and every diff in the round reads against it, so commits other sessions make mid-round hide no work

## [04]-[ROUNDS]

- Rounds over disjoint guidance and disjoint files run at once, each as its own workflow
- Guidance shared by concurrent rounds stays out of all of them, and their `outside` edits reach it
- Focuses over one guidance set run in sequence, each reading what the last one committed
- Interrupted rounds resume from `/workflows` with `p`, their agents continuing where they stopped, and are never relaunched
- Checkouts ahead of the installed plugin run the workflow by `scriptPath` from the plugin's `workflows/` folder

## [05]-[RESULTS]

- `scores` holds per file the statement, declaration, and export counts at base, after the writer, and final
- Each reviewer's score is a verdict with the statements left
- Files a reviewer judged `reshuffled` or `regressed`, or with statements left, start the next round
- `missing` names each reviewer that returned no report, and its score stays null
- `outside` holds merged edits to files no round owned (shared skills, project instructions, memory), with the reviewers behind each
- Outside edits merge across rounds and apply after every round ends
- Edits to the owner's own instruction files outside the project go to the owner as proposals
- Rounds commit their guidance edits and each fixed file by hunk, as other sessions edit the same tree
- This session commits remaining hunks of `paths.code` by hunk, apart from guidance
