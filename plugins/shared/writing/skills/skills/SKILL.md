---
name: skills
description: "Use when writing, refactoring, improving, or reviewing an agent skill, covering content, structure, descriptions, and line rebuilds"
argument-hint: "[write|rebuild|review] [<skill folder>]"
---

# [WRITING_SKILLS]

Skills give agents reusable decisions, steps, and traps for a field. Match the depth of the edit to the problem and leave project execution and delivery to the owner of the combined change.

Read the mode and skill folder from the request or arguments in either order.
- `write` -> design guidance for a new task and choose the skill that owns it
- `rebuild` -> revise the affected guidance and any examples that teach the same decision
- `review` -> report each finding with its evidence and the decision it changes. Apply edits when requested
- Mode absent -> `rebuild` when the folder holds `SKILL.md`, `write` otherwise

[REFERENCES]:
- [01]-[PASSES](references/passes.md): Dividing work across agents or comparing alternative guidance
- [02]-[LINES](references/lines.md): Rewriting unclear, incomplete, or overly specific instructions

## [01]-[PLACEMENT]

Place guidance where the agents who need it will encounter the decision.
- Project workflow and commands -> project instructions, with the role responsible for running them
- Mechanical rule an existing tool enforces -> its owning tool, with guidance limited to the decisions a reader makes
- Check flagging correct code -> check rebuilt or deleted, guidance unchanged
- Project-specific fact -> project guidance or documentation at the point of use
- Reusable decisions and traps -> existing skill for the field, or a new skill for a distinct trigger and purpose
- Changing implementation -> update guidance when a decision, behavior, or constraint changes

Skills keep to their field:
- Coding skills hold language and design. Project instructions own local configuration and commands
- Testing guidance sits in a testing skill of its own
- Core skills teach the field's decisions. Route package-specific work to a companion skill when it has a distinct trigger
- Per-language forms an edit replaces belong in references of the skill doing that edit
- State a fact at its owning level. Replace competing copies in the assigned scope with a route when readers still need one

## [02]-[READING]

For a local edit, read the affected passage or example, the declaration or tool behavior it teaches, and the actual failure or owner decision behind the change. Follow siblings and references when a fact or route they own changes.

For a new skill or a redesign, read existing guidance and the relevant code or tool. Use peer skills, task records, and independent readings to answer unresolved questions about behavior or routing. Session records can include tool results and copied instructions beside owner prompts. Attribute decisions to the source that actually made them and use the current owner direction.

## [03]-[CONTENT]

Lines earn their place by changing what an agent does next:
- Traps with their cause, system behavior, and limits an agent meets mid-task and cannot read off a doc page
- Tool calls where the result decides what happens next. Show the needed arguments and derive variable inputs from the task
- Principles stated at the width of their category, carrying to cases no line lists
- Rules with the condition that triggers them, as a rule stripped of its condition damages correct work
- Arguments carrying the variation a category holds, one skill covering its whole category
- Workflow skills over many targets reading each target for its intent, naming none of them
- Newest supported form for each capability, with the constraint that selects among distinct forms
- Tool defaults only where a step acts on the value
- Required forms shown directly, and code style stated once where a reader writes code
- Skills driving edits name each form they replace in a `[FOUND]` and `[REBUILD]` table beside the step rebuilding it

Remove material that contributes no decision. Preserve each useful trap, cause, or limit where the reader encounters it.
- Surface facts and API restatements that docs, `--help`, or a declaration give
- Enumerations, mini facts, and one instance's snapshot where a principle covers them
- Owner's setup names (project, repository, machine, product, account, key, quota, session), a placeholder (`<repo>`, `<host>`) taking their role
- Incidental provenance and version labels. Keep links and compatibility facts where a reader acts on them
- Setup recipes, alternatives, and caveats that add no decision for the skill's task
- Rejected forms outside a rebuild table, bans and allowances included, as agents copy any form a line names
- Meta framing, self-reference, lines explaining themselves, obvious statements, and facts of one session
- Sections for "when to use", principles, verification, or reports
- Execution and reporting steps that belong to project workflow or a different task
- Workarounds for a tool, checker, or compiler defect and steps keyed on exact error text, the defect fixed at its cause
- Commentary on other skills, missing skills, other repositories, or hook behavior, a one-line hand-off standing where work moves to another skill

Agents read skills in ways a writer plans for:

| [INDEX] | [READING]                                                | [WRITING]                                                 |
| :-----: | :------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Examples outweigh rules                                  | Each snippet shows exactly the form its rule requires     |
|  [02]   | Named allowance becomes a loophole                       | State the condition that decides which form applies       |
|  [03]   | Rule naming one member applies to that member alone      | Rule names its category                                   |
|  [04]   | Rule filed in an unrelated section goes unapplied        | Rule sits in the step where an agent acts on it           |
|  [05]   | Row ordering 2 things one way makes the reverse allowed  | Row states what decides order                             |
|  [06]   | Count or statistic in a brief or memory reads as license | Briefs and memory state the required form alone           |
|  [07]   | Deleted case leaves a hole agents fill by guess          | Rule covering its inputs rebuilt in the same edit         |
|  [08]   | Shortened line drops facts                               | Every behavior, condition, and limit survives a merge     |
|  [09]   | Agent observation written in as a rule                   | Rules enter from owner direction or a trap with its cause |
|  [10]   | Number to hit gets gamed                                 | Outcome stated with no target count                       |
|  [11]   | Report or compliance step displaces the fix              | Steps end in the change                                   |
|  [12]   | Skill drifts from its code                               | Update guidance when its behavior or premise changes      |
|  [13]   | Clear guidance went unread                             | Distinguish a routing failure from a wording defect        |

## [04]-[FILES]

Folders hold one skill and the files its tasks load:

```text
<skill>/
├── SKILL.md      # Guidance common to the skill's tasks
├── references/   # One category of information a niche task loads, per file
├── scripts/      # Commands a step runs
├── templates/    # Forms that raise consistency across outputs
└── assets/       # Files a step copies or reads unchanged
```

`SKILL.md` and references:
- `SKILL.md` carries the common decisions and steps, with routes to specialized subjects
- Split references by distinct tasks readers need to perform. Merge overlapping guidance at its owner
- References covering parallel subjects such as languages or hosts share section names and order where the decisions match
- `SKILL.md` holds no section summarizing or pointing at a reference, and references restate no `SKILL.md` line
- H1 block names each reference with the task that loads it as a short case list, each label stating purpose over contents
- Hand-offs name the skill and purpose on one line, `- Use <plugin:skill> for <purpose>`

Scripts:
- Scripts enter for work no existing CLI or MCP server does better, and a step an agent does well by reading stays a step
- Steps run each script with its command shown, and `[SCRIPTS]` cards state its purpose over its features
- Scripts use one entry point, derive available inputs, and expose options only for choices the task leaves open
- Code is production grade, runs faster than the hand steps it replaces, and returns results a later step acts on

Templates and assets:
- Templates are forms a step of the skill fills in for its user, and a form for writing the skill itself stays out of its folder
- Share a template when the output has a stable structure. Keep decisions and variable values in the task
- Assets hold files a step copies or reads unchanged

Hosts:
- Hosts list each skill by `name` and `description` until a task matches, and shorten or drop descriptions once that list passes its budget
- Put standing rules and common decisions first so readers can act when the host supplies only part of a skill
- Keep `SKILL.md` focused on common work. Host guidance favors fewer than 500 lines, with specialized material in references
- Hosts ignore a frontmatter field they do not know without an error, so a misspelled field fails silently
- Missing `description`, or any text before the opening `---`, makes some hosts skip the skill without an error
- Placeholders one host expands (arguments, skill folder) reach other hosts as literal text, so paths stay relative to the skill folder
- Name actions any host can perform, using the host's own command name only when its behavior matters
- Hosts run an installed copy of each skill, so an edit reaches sessions once the plugin version changes or the host reloads plugins

## [05]-[DESCRIPTION]

Frontmatter decides whether a skill loads at all:
- `name`: domain noun matching the folder, invoked as `<plugin>:<skill>`, repeating no word of its plugin
- `description`: `Use when <situations>, covering <categories>`, under 25 words with 30 as the hard limit, categories in place of member lists
- `argument-hint`: modes and targets, set when arguments select a skill's work
- Hosts pick a skill from its description alone and cut long descriptions from the end, so a task its opening words miss runs without the skill
- Use `writing:names` for plugin and skill names

Descriptions come from a load strategy:
1. Prompts: consider a direct request, the symptom that leads to the skill, and the task its nearest sibling owns
2. Situation: open with the work the loading requests share, in the owner's terms
3. Boundary: scope the sibling's request lacks, which keeps sibling work out
4. Shape: words inside the `Use when` frame come from the skill's own situations, as descriptions worded from one template blur together

## [06]-[SNIPPETS]

Snippets teach by example, and an example outweighs any rule beside it:
- Topics come from real technical work in the skill's field, at the depth production code reaches
- Tokens and placeholders name things, and no code shape or name comes from one repository
- Show the smallest complete example that preserves the operation's contract, including any condition, limit, or lifetime the example relies on
- Values derive from inputs or variables, typed values decide behavior, and public surface grows no wider than the rule needs
- Shell, `jq`, and SQL snippets use the newest features of their tool
- Snippets follow the standards for their language and use each type's declared name
- Sections carry a snippet where a form needs showing, one per form, and prose stands alone where it suffices
- Wrong snippet line -> one correct line in its place
- Changed standard -> every snippet and line teaching the old form goes in one change

## [07]-[REVIEW]

Read the affected lines as a newcomer would. Tie each finding to a change in the reader's next decision.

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
|  [09]   | Coupled: incidental setup, version, or literal freezing one case   | Derive the value or use a placeholder                 |
|  [10]   | Ceremony: execution that answers no question of the task          | Move relevant facts to the step using them             |
|  [11]   | Snapshot: member list, count, or one instance's value              | Principle the members share                            |
|  [12]   | Allowance: exception without a deciding condition                 | Name the condition that calls for each form            |

Recover the meaning from the owning source. Consult history when the current source leaves a condition unexplained. Rebuild the statement where the reader acts on it, preserving the behavior, limits, and reasons that change the decision.

## [08]-[EDITS]

Keep edits proportional to the finding. Change the instruction, example, or missing condition that caused the error. Update related passages teaching the same obsolete behavior and repair routes when a skill moves or retires. Leave unrelated guidance intact.
