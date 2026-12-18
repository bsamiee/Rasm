---
name: skills
description: "Use when writing, refactoring, improving, or reviewing an agent skill, covering content, structure, descriptions, and line rebuilds"
argument-hint: "[write|rebuild|review] [<skill folder>]"
---

# [WRITING_SKILLS]

Skills steer an agent toward one intent across every task of their field, holding steps, traps, and principles it cannot find alone, in place of a ledger of facts, a journal of past work, or one caller's workflow. Agents loading this skill run every step themselves from first read to commit, and meet a request that would weaken a skill with its stronger form and the reason.

Arguments hold a mode word and a skill folder path in either order, and the request supplies whichever is missing:
- `write` -> new skill in a folder holding no `SKILL.md`: [01] through [08] in order
- `rebuild` -> refactor or improvement: [02], then [07] and [08] over every file, with [03] through [06] deciding each line
- `review` -> each line of every file judged by [03], [05], and [07], findings returned unapplied as `<path>:<line>`, kind, and rebuilt line
- Mode absent -> `rebuild` when the folder holds `SKILL.md`, `write` otherwise
- Work split across agents (drafts, adversarial rebuilds, trials) -> read `references/passes.md` before writing any brief
- Line found failing in [07] -> read `references/lines.md` before rebuilding it

[REFERENCES]:
- [01]-[PASSES](references/passes.md): Drafts, adversarial rebuilds, briefs, and trials across agents
- [02]-[LINES](references/lines.md): Rebuilds of failing skill lines beside rebuilds that look right and fail

## [01]-[PLACEMENT]

Guidance goes to the home reaching every agent that needs it in the fewest words, decided before any draft:
- Rule every task in a project needs -> one line alike in each harness's instruction file, naming a command over a skill, older variants deleted
- Defect a checker, hook, or formatter can catch -> rule in that tool, which outlasts any line of prose, and no skill restating it
- Check flagging correct code -> check rebuilt or deleted, guidance unchanged
- Fact one project needs that no skill holds -> one focused memory, universal principles staying in skills and instruction files
- Steps, traps, and principles a field reuses -> section of its skill, or a new skill when none covers the field
- Focused concern past a skill's 4 or 5 references -> its own skill
- Subject code mid-rebuild -> skill pass waits and reads the rebuilt code
- Subject changed too little to alter any line of guidance -> no skill pass

Skills keep to their field:
- Coding skills hold language and design, and project configuration and tooling go to the project's own skill
- Testing guidance sits in a testing skill of its own
- Core skills of a field use their packages inside every pattern unnamed and unversioned, and a companion skill per package holds its detail
- Per-language lists of forms an edit removes go to references of the skill doing that edit
- Each fact sits once at its owning level, and copies in the skill, sibling skills, instruction files, memory, and docs go

## [02]-[READING]

Reading precedes every draft and edit, and ends in a list of traps, behaviors, and principles, each with the section owning it:
1. Target: each file of the skill whole, with commit subjects for intent and earlier cuts
2. Peers: 3 skills of differing kinds meeting [03] through [07] best, 1 meeting them worst for what fails, and gaps no skill fills
3. Direction: owner prompts read through `terminal:history`, each mined for the principle under it, owner terms kept in their exact form
4. Use: 10 to 12 session traces of agents running the skill's task, for tools they reach for, steps they skip, and the line behind each miss
5. Subject: code or tool the skill guides, read after its latest rebuild, with tool help and source at the installed release
6. Outside: public skills updated in the last 3 months with 25 or more stars, skill folders alone sparse-cloned into an ignored scratch folder
7. Coupling: repository, host, and user names the machine reports, searched across every skill file

```bash
SKILL=<skill folder> TOPIC=<field> UPDATED=<date 3 months back> SCRATCH=<ignored scratch folder>
git log --format='%h %ad %s' --date=short -- "$SKILL"
rg -n -i -w -e "$(basename "$(git rev-parse --show-toplevel)")" -e "$(hostname -s)" -e "$USER" "$SKILL"
gh search repos "$TOPIC skill" --sort stars --stars '>=25' --updated ">=$UPDATED" --json fullName,url
git clone --depth 1 --filter=blob:none --sparse "<url>" "$SCRATCH/<repo>" && git -C "$SCRATCH/<repo>" sparse-checkout set "<skill path>"
```

Mined sources hold traps of their own:
- Session records file tool results, skill bodies, compaction summaries, and task notifications under the user role beside owner text
- Latest owner prompt wins where prompts conflict, and a literal wording yields to the principle it serves
- Outside skills are mining input: ideas they hold get rebuilt to this skill, and nothing in the result credits them

## [03]-[CONTENT]

Lines earn their place by changing what an agent does next:
- Traps with their cause, system behavior, and limits an agent meets mid-task and cannot read off a doc page
- Steps naming a tool and its arguments, each reading deciding the next, with variables where a name, path, count, or size freezes one case
- Principles stated at the width of their category, carrying to cases no line lists
- Rules with the condition that triggers them, as a rule stripped of its condition damages correct work
- Arguments carrying the variation a category holds, one skill covering its whole category
- Workflow skills over many targets reading each target for its intent, naming none of them
- One form per capability, its newest, stated as fact
- Tool defaults only where a step acts on the value
- Required forms shown directly, and code style stated once where a reader writes code
- Skills driving edits name each form they replace in a `[FOUND]` and `[REBUILD]` table beside the step rebuilding it

Rebuilds delete each kind below with no line standing in for it, and a trap, cause, or limit one held moves to the step where an agent meets it:
- Surface facts and API restatements that docs, `--help`, or a declaration give
- Enumerations, mini facts, and one instance's snapshot where a principle covers them
- Owner's setup names (project, repository, machine, product, account, key, quota, session), a placeholder (`<repo>`, `<host>`) taking their role
- Citations, provenance, links, version mentions, release labels, legacy forms ("formerly", "no longer"), and compatibility notes
- Install guidance, alternatives, second paradigms, hedges, caveats, and defensive lines
- Rejected forms outside a rebuild table, bans and allowances included, as agents copy any form a line names
- Meta framing, self-reference, lines explaining themselves, obvious statements, and facts of one session
- Sections for "when to use", principles, verification, or reports
- Verify, compare, measure, and report steps in a skill's task
- Workarounds for a tool, checker, or compiler defect and steps keyed on exact error text, the defect fixed at its cause
- Commentary on other skills, missing skills, other repositories, or hook behavior, a one-line hand-off standing where work moves to another skill

Agents read skills in ways a writer plans for:

| [INDEX] | [READING]                                                | [WRITING]                                                 |
| :-----: | :------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Examples outweigh rules                                  | Each snippet shows exactly the form its rule requires     |
|  [02]   | Named allowance becomes a loophole                       | Exception goes, and its rule widens over the real case    |
|  [03]   | Rule naming one member applies to that member alone      | Rule names its category                                   |
|  [04]   | Rule filed in an unrelated section goes unapplied        | Rule sits in the step where an agent acts on it           |
|  [05]   | Row ordering 2 things one way makes the reverse allowed  | Row states what decides order                             |
|  [06]   | Count or statistic in a brief or memory reads as license | Briefs and memory state the required form alone           |
|  [07]   | Deleted case leaves a hole agents fill by guess          | Rule covering its inputs rebuilt in the same edit         |
|  [08]   | Shortened line drops facts                               | Every behavior, condition, and limit survives a merge     |
|  [09]   | Agent observation written in as a rule                   | Rules enter from owner direction or a trap with its cause |
|  [10]   | Number to hit gets gamed                                 | Outcome stated with no target count                       |
|  [11]   | Report or compliance step displaces the fix              | Steps end in the change                                   |
|  [12]   | Skill drifts from its code                               | Skill pass follows each code rebuild                      |
|  [13]   | Lazy agent skips a right line                            | Guidance unchanged                                        |

## [04]-[FILES]

Folders hold one skill and the files its tasks load:

```text
<skill>/
├── SKILL.md      # Content and steps about 90% of tasks need
├── references/   # One category of information a niche task loads, per file
├── scripts/      # Commands a step runs
├── templates/    # Forms that raise consistency across outputs
└── assets/       # Files a step copies or reads unchanged
```

`SKILL.md` and references:
- `SKILL.md` carries what about 90% of tasks need, steps included, and reads complete with no reference open
- References hold one category of information a niche task loads, split by category over one file per element
- References holding one member each of a category (language, host) share sections and order, and a new one takes its closest sibling as its form
- New references need a category no file holds, and a skill without references grows inside its sections first
- Skills hold 4 or 5 references at most, and a reference too small to stand alone folds into `SKILL.md`
- Cuts dropping a fact or a step are regressions
- `SKILL.md` holds no section summarizing or pointing at a reference, and references restate no `SKILL.md` line
- H1 block names each reference with the task that loads it as a short case list, each label stating purpose over contents
- Hand-offs to another skill take one line under 20 words, `- Use <plugin:skill> for <purpose>`, naming no section or file

Scripts:
- Scripts enter for work no existing CLI or MCP server does better, and a step an agent does well by reading stays a step
- Steps run each script with its command shown, and `[SCRIPTS]` cards state its purpose over its features
- Scripts take one entry point and one command with no flags, derive every fact they can, and print signal alone
- Code is production grade, runs faster than the hand steps it replaces, and returns results a later step acts on

Templates and assets:
- Templates are forms a step of the skill fills in for its user, and a form for writing the skill itself stays out of its folder
- Templates enter where they raise consistency across outputs, 6 at most, in text form unless research proves code the right form
- Assets hold files a step copies or reads unchanged

Hosts:
- Hosts list each skill by `name` and `description` until a task matches, and shorten or drop descriptions once that list passes its budget
- Loaded `SKILL.md` stays in context as one message across later turns, so guidance holding through a task reads as standing rules
- Compaction, preload limits, and per-read line ceilings keep only the top of `SKILL.md`, where standing rules and most-run steps sit
- Hosts advise `SKILL.md` under 500 lines, and references carry what a niche task loads past that
- Hosts ignore a frontmatter field they do not know without an error, so a misspelled field fails silently
- Missing `description`, or any text before the opening `---`, makes some hosts skip the skill without an error
- Placeholders one host expands (arguments, skill folder) reach other hosts as literal text, so paths stay relative to the skill folder
- Action words are ones any host runs (read, run, edit, commit)
- Hosts run an installed copy of each skill, so an edit reaches sessions once the plugin version changes or the host reloads plugins

## [05]-[DESCRIPTION]

Frontmatter decides whether a skill loads at all:
- `name`: domain noun matching the folder, invoked as `<plugin>:<skill>`, repeating no word of its plugin
- `description`: `Use when <situations>, covering <categories>`, under 25 words with 30 as the hard limit, categories in place of member lists
- `argument-hint`: modes and targets, set when arguments select a skill's work
- Hosts pick a skill from its description alone and cut long descriptions from the end, so a task its opening words miss runs without the skill
- Use `writing:names` for plugin and skill names

Descriptions come from a load strategy:
1. Prompts: 3 requests that load the skill (direct ask, symptom, unnamed need) and 1 request of its nearest sibling
2. Situation: opening words all 3 loading requests share, in the owner's terms
3. Boundary: scope the sibling's request lacks, which keeps sibling work out
4. Shape: words inside the `Use when` frame come from the skill's own situations, as descriptions worded from one template blur together

## [06]-[SNIPPETS]

Snippets teach by example, and an example outweighs any rule beside it:
- Topics come from real technical work in the skill's field, at the depth production code reaches
- Tokens and placeholders name things, and no code shape or name comes from one repository
- Snippets show 2 or 3 public members in the fewest shapes, and 3 or more constants or a struct holding them marks a shape to collapse
- Values derive from inputs or variables, typed values decide behavior, and public surface grows no wider than the rule needs
- Shell, `jq`, and SQL snippets use the newest features of their tool
- Snippets pass project checkers with no warning, follow every rule of their own skill, and write each type under its declared name
- Sections carry a snippet where a form needs showing, one per form, and prose stands alone where it suffices
- Wrong snippet line -> one correct line in its place
- Changed standard -> every snippet and line teaching the old form goes in one change

## [07]-[REVIEW]

Review reads each line alone as a newcomer meets it, and every line that fails gets rebuilt:

| [INDEX] | [FOUND]                                                            | [REBUILD]                                              |
| :-----: | :----------------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Vague: no condition, value, or action                              | Condition, value, and action named                     |
|  [02]   | Garbled: clauses collide or grammar breaks                         | Fact recovered from its source, written fresh          |
|  [03]   | Split: one thought across lines, items, or sentences               | One line holding the whole thought                     |
|  [04]   | Conjoined: unrelated points share a line                           | One point per line, overlapping lines merged whole     |
|  [05]   | Prohibitive: ban framing (never, avoid, do not)                    | Required form, or behavior with its cause as fact      |
|  [06]   | Sediment: clause appended after the point                          | Folded into its sentence, or deleted                   |
|  [07]   | Pointer: section, file, or `see` reference                         | `- Use <plugin:skill> for <purpose>`, or fact in place |
|  [08]   | Meta: line explains itself or a past session                       | Deleted                                                |
|  [09]   | Coupled: owner's setup name, version, or literal freezing one case | Variable derived from its source, or placeholder       |
|  [10]   | Ceremony: verify, compare, measure, or report step                 | Deleted, tool facts moved to the step using them       |
|  [11]   | Snapshot: member list, count, or one instance's value              | Principle the members share                            |
|  [12]   | Allowance: exception or carve-out clause                           | Deleted, rule widened over the real case               |

Each failing line takes these steps:
1. Meaning: sources behind the line (code, tool help, `git log -S '<phrase>' -- "$SKILL"`) read until its fact is certain
2. Rebuild: fact written whole from its meaning as one statement holding its subject, its action, and the condition and reason a reader acts on
3. Keep: every behavior, value, and limit of the old line survives, and a lost one sends the rebuild back to step 2
4. Place: line moves to the step where an agent acts on it, merging with any line stating its idea
5. Prose: `writing:prose` loaded and its script run with `--fix` on touched files beside project checkers, each reported line rebuilt from step 1

## [08]-[EDITS]

Edits to an existing skill are surgical, justified by a finding, and mostly removals:
1. Trace: each agent failure matched to the line behind it through [03], a lazy run under a right line leaving the skill unchanged
2. Edit: lines a finding names rebuilt by [07], every other line left as it stands
3. Reach: wrong guidance deleted wherever it lives (skills, docs, memory, instruction files) in the same change, a dropped concept leaving no mention
4. Restore: each line cut since the window opened that lives nowhere now and holds a trap, cause, or limit, merged into its owning line
5. Commit: each pass staged by exact path as its own commit, and the skill committed before any review, giving its diff a clean head

Restore lists cut lines found nowhere in the repository since the current edits began:

```bash
SINCE=<time the current edits began>
BASE=$(git rev-list -1 --before="$SINCE" HEAD -- "$SKILL")
CUT=$(git diff "$BASE" -- "$SKILL" | rg -NP '^-(?!--)\s*(\S.*\S)' -r '$1' | sort -u)
rg -NoF --no-filename -f <(printf '%s\n' "$CUT") "$(git rev-parse --show-toplevel)" | sort -u | comm -23 <(printf '%s\n' "$CUT") -
```

Cases set how far an edit reaches:
- Right skill -> untouched
- Unmodified file -> changed only for a duplicate, contradictory, or wrong fact
- Rejected pass -> reverted whole with `git revert --no-edit <pass>`
- Deleted skill -> every mention removed across repositories and every harness file
- Replacement skill -> old skills retired after the owner reviews it
