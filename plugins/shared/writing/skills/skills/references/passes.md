# [PASSES]

Skills built or rebuilt across agents run each stage in order, as first drafts from any agent are weak.

## [01]-[STAGES]

Stages read what the last one committed:
1. Drafts: agents on more than one model family each draft the whole skill from identical inputs, each in its own folder
2. Merge: one harsh critique of every draft against evidence, then one draft built from the strongest parts of each
3. Rebuilds: 2 or 3 fresh adversarial agents in turn, each rebuilding the whole merged skill with an intent of its own
4. Prose: one agent rebuilds every modified line under `writing:prose`
5. Cohesion: one agent reads every file from line 1 to its end for order, duplicates, contradictions, and seams between passes
6. Depth: one pass per file for its weakest section and missing traps
7. Trial: runs of the skill's tasks with and without it, by [04]

Adversary intents differ by pass:
- Coverage: every owner rule and trap of the evidence sits at its owning line
- Reader: a newcomer follows each line on first read and acts correctly
- Reduction: every line holds a fact no other line holds, with none compacted past its meaning
- Coupling: no line names a machine, repository, account, or version, and every literal derives from its source

## [02]-[BRIEFS]

Briefs hold goal, context, and whole scope, word for word the same in every wave:
- Briefs name files an agent would not load on its own, leaving out its skills and instruction files
- Briefs carry no wave number, agent count, narrowed focus, or check step
- Delegated agents receive no message mid-run, and each brief carries everything its run needs
- Owners read each brief with every earlier correction folded in

## [03]-[ADVERSARIES]

Adversaries read every writer input whole and the writer's diff, and report findings of value alone:

```bash
git diff "$BASE" -- "$SKILL"
```

- Each finding returns as `{path, old, new, evidence}` with a verdict of apply, merge, or reject
- Each shortfall traces to its guidance line as `<path>:<line>`, marked `loaded` when its agent had the skill in context
- Edits to files no pass owns return to the main session as proposals, merged after every pass ends
- Harsh critics compare each skill with top public skills of its task and hand their links to the owner
- Each pass ends in a commit the next pass reads from

## [04]-[TRIALS]

Skills prove themselves in use, with grading written before any run:
1. Basis: what a correct task result holds, written first
2. Runs: agents run 4 or 5 tasks of the category with and without the skill, told the task and no tool, through a host eval runner if one exists
3. Isolation: runs start with no home folder, shell history, or owner prompts, as each leaks the answer
4. Judge: runs compared on outcome and step count, each miss traced to the line behind it

## [05]-[SHARED_TREE]

Other sessions write the same tree while passes run:
- Drafts and scratch files sit outside the repository, and every command takes absolute paths, as a failed `cd` lands its next edit in a real file
- Deletes name exact files, as a wildcard in a shared folder removes other agents' work
- Commits stage exact paths, and amends touch the agent's own commit alone
- Resumed workflows match steps by position, and step order stays fixed between a run and its resume
