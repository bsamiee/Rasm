---
name: antigravity
description: "Use when work needs what Google's agent does natively and this one does not: watching video or hearing audio, judging or generating images, reading scanned or long PDFs by sight, Google-grounded web research, cheap bulk passes over many files, a long build left running on Google's quota, or a second implementer, reviewer, or prose writer from another model family, covering headless `agy` runs, model choice, briefs, and structured results"
---

# [DELEGATE_ANTIGRAVITY]

`agy -p` runs Google's Antigravity agent headless in the current folder. It reads `~/.gemini/AGENTS.md` on every run, so a brief states the job and never the tools or rules that file holds. Work spanning a package or product goes through a planning swarm and a building swarm on one conversation.

## [01]-[JOBS]

Every job runs on `gemini-4-neon`:

| [INDEX] | [JOB]               | [WHAT_IT_DOES]                                                                | [EFFORT] |
| :-----: | :------------------ | :---------------------------------------------------------------------------- | :------- |
|  [01]   | Watch and listen    | Video and audio files up to 100 MB read directly: events, cuts, speech, sync  | `high`   |
|  [02]   | Look                | Images, renders against references, scanned pages, boards, UI screenshots     | `high`   |
|  [03]   | Make images         | Images generated and edited by Google's image model, copied to a named path   | `high`   |
|  [04]   | Research            | Google Search answers with cited links, a second search index                 | `high`   |
|  [05]   | Bulk                | One small judgment over many files: captions, alt text, tagging, OCR cleanup  | `high`   |
|  [06]   | Build               | Bounded change its brief states                                               | `xhigh`  |
|  [07]   | Grind               | Long build or fix loop under `/goal`, against a done condition and state file | `xhigh`  |
|  [08]   | Review              | Defects in a diff or module as `path:line` findings                           | `xhigh`  |
|  [09]   | Draft               | Prose for outside readers from supplied facts: announcement, README, notes    | `high`   |
|  [10]   | Hard second opinion | One difficult design or security question for a different model family        | `xhigh`  |
|  [11]   | Plan                | Package or product mapped by a swarm, written as a plan and its sub-plans     | Setting  |
|  [12]   | Rebuild             | Approved plan built by a swarm on the conversation that planned it            | Setting  |

Mode is this session's call per run: `read` changes no file, `write` edits files in place in this checkout. Build, Grind, Make images, Draft, and Rebuild write, Plan writes its plan files alone, every other job reads, and findings go to a fresh write run.

Use `tool:t3` to start or resume a thread on any host, choose its account at launch, and follow it across sessions.

Build and Grind take parallel work and problems this session stalled on. Quick questions, edits to files this session is editing, and anything waited on stay here: a run takes minutes.

## [02]-[RUN]

Every `agy` command runs through `mcp__delegate__run` (found through tool search):

```json
{
    "command": "agy -p \"$(< <brief>)\" --disable-slash-commands --model gemini-4-neon --effort <effort> <mode> --output-format json --print-timeout 60m > <result.json>",
    "description": "<job> <subject>",
    "limit": "70 minutes"
}
```

- Limit: the run ends at `limit`, so it sits above `--print-timeout`, which lets `agy` answer first
- Folder: run from the folder holding the files, `--add-dir <dir>` adds another with read and write access
- Skills: runs inside this checkout load its skills, a body past 24,000 bytes is cut, so a build brief names its coding skill file to read
- Slash: `-p` reads a prompt opening with `/` as a slash command, so a brief opening with a path needs `--disable-slash-commands`
- Tier: `/run-workflow` agents take `--model` unless the task names `flash_lite` (Gemini 3.5 Flash-Lite), `flash`, or `pro` (both Gemini 3.8 Flash)
- Results: `~/.gemini/antigravity-cli/brain/<conversation_id>/.system_generated/tasks/` holds workflow agent results, one failure cancels the rest
- Model: `agy models > <models.txt>` lists slugs, a base name (`gemini-4-neon`) takes medium effort
- Effort: `--effort <level>` picks a base name's variant, Neon and Hydrogen alone have `xhigh`, Orchestrator slugs take none
- Orchestrator: `gemini-pro-orchestrator` slugs open each turn with a read-only plan on their named model (Carbon unnamed), then an executor edits
- Executor: Gemini 4 Hydrogen unless `--settings` names another, and one model at one effort in both roles runs as that model alone
- Refusal: an unknown slug, an `--effort` the model lacks, or one conflicting with the slug's suffix exits 1 with no fallback
- Quota: `agy -p /usage --output-format json > <usage.json>` costs no turn and returns `remaining_fraction` per model group for 5h and weekly windows
- Data: `--json-schema '<schema>'` or a schema file returns the answer in `.structured_output`, the schema root is `"type":"object"`
- Read: `--settings '{"permissions":{"deny":["write_file(*)"]}}'` refuses file writes, while shell tools (`ffprobe`, `mutool`) can still write
- Look-only: adding `"command(*)"` to that list refuses every shell command
- Write: no `--settings`, the brief alone bounds the run's task
- Timeout: without `--print-timeout` a run waits for every background task, a grind takes its length in hours
- Follow-up: `--conversation <conversation_id>` continues that run with its context, `-c` the last run of the current folder

One process answers many prompts with `--input-format stream-json --output-format stream-json < <prompts.jsonl>`: each line `{"event":"user","message":{"content":"<prompt>"}}` returns one `result` event, and the end of the file ends the run.

Slash commands opening a `-p` prompt start a turn without `--disable-slash-commands`, and commands stack in the order written (`/plan /swarm <task>`):

| [INDEX] | [COMMAND]       | [TURN]                                                                    | [TAKES]                                  |
| :-----: | :-------------- | :------------------------------------------------------------------------ | :--------------------------------------- |
|  [01]   | `/plan`         | Reads, writes a plan, and ends for approval under every review setting    | Work with an open shape                  |
|  [02]   | `/swarm`        | Conversation coordinates named workers over one shared message board      | Broad work in separate parts             |
|  [03]   | `/run-workflow` | Agent writes a Python script running agents in stages and merging results | One step repeated over many items        |
|  [04]   | `/boost`        | Workers attack and fix one solution until it holds                        | One hard fault, race, or algorithm       |
|  [05]   | `/goal`         | Agent audits its work until it answers `<!-- GOAL_COMPLETE -->`           | One long objective with a done condition |
|  [06]   | `/teamwork`     | Teams run milestones on Hydrogen in a project folder of their own         | Campaigns a benchmark or proof decides   |

## [03]-[LARGE_WORK]

Rebuild runs as a fresh swarm, so its builders start from finished plan files and not from hours of debate:
1. Foundation: this session writes one file in an ignored folder: goal, settled decisions, open questions, known faults, reading list, quality
2. Plan: `/plan /swarm` maps from that file and writes `plan.md` with one sub-plan a concept beside it
3. Review: this session reads every plan file against the foundation and corrects it in place
4. Rebuild: `/swarm` in a new conversation builds the approved plan

```json
{
    "command": "agy -p \"$(< <brief>)\" [--conversation <id>] --model gemini-pro-orchestrator-neon --settings '{\"orchestrator\":{\"planner\":\"Gemini 4 Neon (XHigh)\",\"executor\":\"Gemini 4 Neon (High)\"}}' --output-format json --print-timeout 150m > <result.json>",
    "description": "<plan or rebuild> <subject>",
    "limit": "160 minutes"
}
```

Plan brief:

```text
/plan /swarm Plan <work>. Its foundation is `<foundation>`: settled, and read first by every member.

Map with 4 to 12 read-only workers, as many as there are separate questions: some read a part of the code whole with its callers, others a package to the
depth of its public API, and one the strongest designs outside. They post decisions with the line or member that proves them and settle disagreements on
the board. Change no source.

Then write in `<dir>`, and nothing else:
- `plan.md`: what the result is, its types with signatures, who owns what, the file tree, and the sub-plans in build order with what runs side by side
- `NN-<concept>.md`, one a concept: signatures, the calls that replace hand-written parts, files created, changed, and deleted, callers moved, and cases
  to get right. A worker builds from `plan.md` and its own sub-plan alone

Every line is something to build or a decision that binds it. Leave out how you know, what you read, what was weighed, and any summary.

Last, a worker who wrote none of it attacks the plan for a concept that could go, a package member it missed, a capability it loses, and a line no builder
needs, and what falls is rebuilt.
```

Rebuild brief:

```text
/swarm Build <work>, whole, from its approved plan in `<dir>`.

One worker builds one sub-plan in the order `plan.md` gives, and reads the foundation, `plan.md`, its sub-plan, every file it changes, and every caller it
moves first. After each wave, a worker who wrote none of it improves the files in place as their adversary.

Read before writing: <instruction file, language standards, coding skills>.

What the code must be: <6 to 10 lines of quality, the plan as its floor: where a package or the code allows a stronger form, that form is built and the
plan's line corrected>.

Others write in this tree: leave <paths> alone. Run no build, test, or check, and use no git.

End with what stands, what differs from the plan and why it is stronger, and what is not built.
```

- Approval: a plan run exits `0` with no source changed, and its files hold all a rebuild starts from
- Files: a plan lands beside the conversation's logs unless its brief names a folder
- Models: workers run on the conversation's model, an orchestrator's planner included, until a brief names another for a worker
- Workspace: workers share the checkout, and one owner a file keeps the coordinator from giving them copies of it
- Quota: every worker draws on one account, and a member out of quota pauses until a new post reaches it, so `/usage` runs before each swarm
- Account: a run keeps the login it opened with, and a login changed later reaches the next run

## [04]-[BRIEF]

- Material first, question last: paths to the files, then what is wanted from them
- Answer form: a table of timecodes, `path:line` findings, a file written to a named path, a verdict with its evidence and doubts
- Answers this session reads as data take a `--json-schema` in place of a described form
- For a visual judge, the artifact and the reference alone, never the plan or the code that produced it
- For video holding small text (terminal, code, hashes), a copy cropped to that region and upscaled 2x: characters read wrong at 720p
- For a write, the task and no commit
- For a review, the diff range and its intent alone, never findings this session already holds, as `agy` has no review command of its own
- For a draft, the facts and the reader, never an earlier draft
- For a grind, the done condition, a minimum number of passes, and a state file it rewrites each pass with the open problems
- Headless runs ask nothing: `agy` decides each open choice itself, so the brief states every choice that matters

## [05]-[RESULT]

Reports and the files they name decide a run's result, and `agy` exits with these codes:

| [INDEX] | [EXIT] | [MEANS]                                                                            |
| :-----: | :----- | :--------------------------------------------------------------------------------- |
|  [01]   | `0`    | Turn finished, refused tool actions included                                       |
|  [02]   | `1`    | Rejected before any turn: model, effort, schema, or `--settings` key               |
|  [03]   | `2`    | Conflicting flags, or a slash command on stream-json input                         |
|  [04]   | `3`    | Model failure or `--print-timeout` expiry, with an `AGY_ERROR` JSON line on stderr |

- Good results have exit `0`, field `status` `SUCCESS`, no `finished_reason`, `denied_actions` at 0 items, and a `response` of some length
- Timed-out runs return a partial `response` with `finished_reason` `print_timeout`
- Answers this session uses are read from the result file, and the report alone judges whether a run worked
- Generated images sit in the run's artifacts until a shell or file write copies them, which a look-only run refuses
- Neon checks code it changes and guesses about code it only describes, and a build is judged by its diff
