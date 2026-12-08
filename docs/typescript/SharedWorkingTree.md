# [SHARED_WORKING_TREE]

Rules for several agents editing one checkout at once. Every agent's commit hook and every nx run loads the whole project graph, so one agent's half-applied edit stops all of them.

## [01]-[FAILURE]

A change spanning modules, applied one file at a time, leaves the tree in states no commit ever held. In this repository the graph loads plugin modules, Vite configs and Cloudflare configs on every `nx` command. Each intermediate state is therefore a workspace-wide outage until the last file lands.

Four outages from uncommitted partial edits in one session:

| [INDEX] | [PARTIAL_EDIT]                                                        | [ERROR_EVERY_AGENT_SAW]                                       |
| :-----: | :-------------------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Nx plugin SDK changed its API before any plugin adopted it            | createNodes threw in every plugin (`node is not a function`)  |
|  [02]   | Readers imported a package subpath before package.json exported it    | `ERR_PACKAGE_PATH_NOT_EXPORTED` from three app configs        |
|  [03]   | A module moved while a Vite config still imported its old path        | `failed to load config`                                       |
|  [04]   | A worker module half rewritten                                        | `evaluate(...).then is not a function` across plugin checks   |

## [02]-[RULES]

How to land a change without breaking the graph:
- Change a declaring module and every importer in one step: exports, renames, signature changes and moves alike.
- Stage a change spanning modules outside the tree. A resolve hook (`node:module` `registerHooks`) maps the declaring module and its importers to staged copies. When the staged run passes, land them in one copy.
- Prove each landing at once: `node --input-type=module -e "await import('<module>')"` for a module the graph loads, then `nx show projects` exits 0.
- Restore the file at once when either check fails. Never edit on top of a broken graph, because every other agent's next commit fails with it.
- Commit by named paths (`git add -A -- $P && git commit -- $P && git reset -- $P`), so one agent's commit never carries another agent's half-finished files.
- Commit a shared lockfile or catalog through `git commit-tree` and a compare-and-swap `git update-ref`, carrying only that agent's hunks.

## [03]-[COORDINATION]

How a coordinator keeps parallel agents from colliding:
- Folders are assigned disjointly. An agent runs `git status --short -- <file>` before editing outside its folders, and leaves any file another agent holds dirty.
- A graph-breaking agent is a critical interruption: the coordinator names the file and the error, and the agent restores or finishes in its next step.
- A change one agent needs in another agent's folder goes into its report or a message, never into a direct edit.
- Agents gate on `hk check` alone and never run `nx` targets, so no agent spends machine time on trial runs over a tree others are editing
- A finished agent commits, then ends its turn with one `nx request: <project>:<target> ...` line naming every target its work needs
- The coordinator runs pending requests in one batch, attributes each finding to the agent whose files hold it, and returns every finding at once for one fix pass

## [04]-[READING_FAILURES]

Some checks run the real workspace twice, such as a warm-graph test that measures the second `nx show projects`. Another agent's edit between the two runs fails them with no regression in the code under test. Rerun such a check with a file-change snapshot taken before and after the run before blaming a commit.
