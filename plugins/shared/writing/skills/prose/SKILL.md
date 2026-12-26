---
name: prose
description: "Use when drafting, rewriting, or reviewing project prose, covering terminology, technical explanations, Markdown, comments, and messages"
---

# [WRITING_PROSE]

Applies to project prose in Markdown, comments, and messages. Rewrites preserve facts, conditions, and stated uncertainty. Use `writing:names` when choosing identity or structural names.

[REFERENCES]:
- [01]-[WORD_MAP](references/word-map.md): Word choice
- [02]-[REWRITES](references/rewrites.md): Rewrite examples
- [03]-[ACTIONS](references/actions.md): Reader action verbs

[SCRIPTS]:
- [01]-[PROSE](scripts/prose.py): Format Markdown and source comments in edited files

## [01]-[TERMINOLOGY]

Terms come from current documentation of their language, tool, or field at the newest standard the project supports, and meet each condition:
- Documentation uses the term with that meaning
- Term names what the thing is
- Verbs name the operation

Words that fail take the current term for what they name, real field terms (SIMD lane) stay:

| [INDEX] | [COINED]                                                          | [REAL]                                                           |
| :-----: | :---------------------------------------------------------------- | :--------------------------------------------------------------- |
|  [01]   | `ship`, `shipped`, `shipping`                                     | `publish`, `include`, `copy`, `release`                          |
|  [02]   | `seat`, `seated`, `roster`                                        | `register`, `place`, `list`                                      |
|  [03]   | `admit`, `admission`, `blessed`, `mint`, `minted`                 | `accept`, `validate`, `approved`, `create`, `issue`              |
|  [04]   | `strata`, `stratum`, `substrate`, `fabric`, `backbone`            | `layer`, `base`, `infrastructure`                                |
|  [05]   | `lane`, `realm`, `landscape`, `surface`                           | `pipeline`, `packaging project`, `area`, `feature set`           |
|  [06]   | `capsule`, `island`, `box` (as isolation)                         | `package`, `module`, `sandbox`, `host`                           |
|  [07]   | `rung`, `ladder`                                                  | `arm`, `case`, `chain of guard clauses`                          |
|  [08]   | `charter`, `doctrine`, `law`, `ruling`, `canon`                   | `rule`, `policy`, `decision`, `convention`                       |
|  [09]   | `anchor` (as a metaphor)                                          | `pin`, `root`, `reference`, `positive rule`                      |
|  [10]   | `payload` (outside a message, request, or call body)              | `file`, `asset`, `content`, `package path`, `arguments`          |
|  [11]   | `vocabulary table`, `closed family`                               | `lookup table`, `const object`, `sealed hierarchy`               |
|  [12]   | `custody`, `custodian`, `posture`, `guardrail`, `beacon`, `lamp`  | `storage`, `holder`, `configuration`, `check`, `signal`, `light` |
|  [13]   | `verb` (for a CLI action), `twin`, `sibling variant`              | `subcommand`, `overload`, `suffix variant`                       |
|  [14]   | `rides`, `carries`, `travels`, `lives`, `furnished` (for a value) | `holds`, `stores`, `sets`, `supplies`, `belongs to`, `goes in`   |
|  [15]   | `pool` (concurrent jobs), `fan-out degree`                        | `degree of parallelism`                                          |
|  [16]   | `phantom`, `ghost`, `census`, `sweep` (check)                     | `missing`, `undefined`, `coverage check`, `assertion`            |
|  [17]   | `materialize`, `pristine`, `in-flight` (change)                   | `write`, `empty`, `uncommitted`                                  |
|  [18]   | `interior`, `flips`, `mirrors` (as matches)                       | `inside`, `disabled`, `matches`                                  |
|  [19]   | `bare` (name), `edge` (as a boundary), `bespoke`                  | `unqualified`, `boundary`, `custom`                              |
|  [20]   | `weave`, `unlock`, `surfaces` (verb)                              | `insert`, `enable`, `throws`                                     |
|  [21]   | `topology` (declared resources), `estate` (program)               | `resources`, `program`                                           |
|  [22]   | `intent` (an input value)                                         | `value`                                                          |
|  [23]   | `blanket` (catch-all), `peers on`, `floors` (version)             | `discard`, `declares a peer on`, `requires or later`             |
|  [24]   | `host-free`, `feature parity`                                     | `without a browser`, `covers the same cases`                     |
|  [25]   | `repair` (missing asset), `unrecord`, `unstock`, `inert`          | `add`, `delete`, `remove`, `does nothing`                        |
|  [26]   | `harmless` (repeated call), `wiring`, `wired`                     | `changes nothing`, `composing`, `registered`                     |
|  [27]   | `building blocks` (after package name)                            | `primitives`                                                     |
|  [28]   | `shim`, `migration shim`                                          | `adapter`, `the old path`                                        |
|  [29]   | `land` (change), `settle`                                         | `commit`, `write`, `finish`                                      |
|  [30]   | `pluggable`, `publication-quality`, `settled` (fact)              | Delete                                                           |
|  [31]   | `toolkit`, `suite` (after a package name), `hard-won`             | Delete                                                           |

Names in prose:
- Write code identifiers and commands in backticks with exact spelling. Use plain text for tool and product names used as words
- Preserve control labels and text another system resolves or emits
- Guidance examples, snippets, and comments use placeholder names (`<tool>`, `<dir>`, `Item`) and neutral values
- Repository, product, and organization names belong in required identifiers, package descriptions, CLI help, README openings, and product contrasts

## [02]-[REMOVALS]

Words stay only when rereading the sentence without them loses something of value:
- Words that narrow what a sentence permits (`only`, `alone`, `in place of`, `nothing else`) stay
- Restore ordinary grammar after a cut. Join related clauses with a conjunction or give independent statements their own sentences
- Facts after additive markers join their list or stand alone
- Obvious reasons and reasons readers cannot act on go with their connective
- Tool behavior and decision criteria precede instructions as conditions or stand as facts
- Preserve the difference between an observation, a hypothesis, and a confirmed cause
- Real values keep their original spelling, counts of items a reader can see go
- Versions stay in their project file, or in prose where a fact holds for one version alone

Keep observations with their conditions in reports. In reusable guidance, state the decision the evidence supports.

| [INDEX] | [OBSERVATION]                                           | [KEEP]                                               |
| :-----: | :------------------------------------------------------ | :--------------------------------------------------- |
|  [01]   | Duration, size, or count an output printed              | Measured result and conditions when relevant         |
|  [02]   | Line number in a generated or external file             | Literal the code spells, read through a search       |
|  [03]   | Release version, issue number, or defect of one release | Behavior, and retirement condition when one is known |
|  [04]   | Path, key, or name of one run or session                | Placeholder form (`<run>`, `<session>`)              |

Name the source of a threshold and the condition where it applies. Distinguish a configured value, a tool limit, and a measurement.

Examples are commands, sequences, or cases of a file's subject with a source on disk or in tool documentation.

## [03]-[SENTENCES]

Sentences state one plain point a newcomer understands on first read, in active voice and simple present or past, with the condition and reason a reader acts on and no hedge or partial fact:
- Fragments and chained clauses on one concept become one statement with its condition and reason
- Entries state one fact or purpose; list items, steps, and table rows use one line under 150 columns
- Entries open with a capital letter, an identifier, or a tool name and end without a period
- Second sentences in an entry hold only a fact a reader acts on
- Long passages and oversized entries are rebuilt whole into fewer words; one point split across sentences or items keeps the defect
- `plus` names a math operation alone, elsewhere the word goes with no replacement
- Join clauses only when they express one fact and the relationship stays clear
- Lines a reader must act on are instructions, lines that record what a system does are statements
- Statements and entries open with subject nouns, plural when generic, or instruction verbs; conditions precede verbs with a comma
- Noun chains stop at 3 words, a longer chain is rebuilt whole
- Instructions state required forms positively; restrictions describing behavior stay as facts
- Forbidden forms go in the section's anti-pattern table beside the correct form, or stay as facts when the section has none
- Warnings precede their step and state its command or condition, then its risk
- Statements name their actor as subject, passive voice stays for an unknown actor
- Use `must` for a requirement, `can` for a possibility, and `will` for an expected next event
- State advice as a recommendation and name the condition that favors it. Preserve uncertainty when evidence leaves the cause open
- One word names one concept across a file and every file of its area, identifiers included
- Contractions expand, present perfect becomes simple past or present, spelling is American
- Em dashes appear as `value — description` in a list item or table cell alone
- Case lists map each condition to its action as `<condition> -> <action>`, one case per item
- Parentheses hold a phrase, a sentence inside them folds into its sentence or goes
- Tail clauses (participle or relative clause after a comma) fold into their sentence or go
- Use a parenthetical or list for examples when it shortens the sentence without losing the relation
- Spell out `e.g.` and `i.e.`, name the items behind `etc.`, and state whether `and/or` means one or both
- Replace vague pronouns and demonstratives with the noun when the reference could point to different subjects
- Text omits subjects supplied by its field, heading, or file
- Subject names stay where a text spans more than one subject or a fact otherwise attaches to another subject
- Facts sit where readers need them without passage cross-references
- Questions outside a quoted message become fact or purpose

Articles distinguish a specific referent from an arbitrary instance. Keep them where the distinction or ordinary grammar needs them. Rebuild generic subjects and redundant appositions as whole phrases.

- Sentence and entry text opens without articles, including text after field keys or markup
- Nouns before an identifier take no article (target `lint`)
- Use a compound noun or possessive where it keeps the relationship clear (`store keys`, `file's diff`)
- Appositions listing an output or a file's contents drop

## [04]-[DOCUMENTS]

Sections follow work or dependency order under `## [NN]-[NOUN]` headings without parentheses and introduce their list or table:
- Each fact appears once in its owning file and section, including facts shared by skills and references
- Sentences repeating context from their file, heading, code, or preceding text go
- Paths and names that locate what a sentence acts on stay
- Subject, scope, or value differences are distinct facts; conflicts retain wording from the owning source
- Facts unique to a deleted sentence join a rewrite of the topic's owning line
- Openings name one scope category; other descriptions of a file, section, or skill go
- Reference topics stay in reference files; pointers use one line, `Use <name> for <purpose>`
- Pointers name files and purposes; internal headings, rows, lines, and categories drift
- Pointer purposes name one category a reader recognizes a task by, a list stays where no term covers its members
- State exclusive requirements explicitly when the choice of source changes the result
- Link the source when readers need the original evidence, instructions, or file
- Tree and index lines with a list as their fact keep the list
- Guidance states category rules; code members, quirks, and tool configuration rows stay with their owner
- Labels for commands, identifiers, paths, sections, diagram nodes, and references state purpose; contents and steps stay with their owner
- Steps that name a command hold one reading that decides what follows
- Paragraphs keep one topic on one line without a column limit; parallel cases use a list, table, or one sentence of phrases
- List items share one grammatical form and follow their lead-in colon without a blank line
- Items under an uppercase label hold the sentences the label needs
- Files open with one `# [TOKEN]`; `##` numbers start at `[01]` in file order and `###` restart under each `##`
- Headings holding one code span alone name a symbol and take no number or label
- Labels close with `:` before their list or table, entry leaders are `[NN]-[TOKEN]:` chains
- Link cards number from `[01]` among sibling entries, the file stem as their token
- One blank line follows a heading or surrounds a table, at most one separates other blocks, none ends a line or the file
- Labels and sentence position give emphasis, `**` and `_` markers, emoji, and uppercase words outside code and `[LABELS]` go

Snippets show one package rule or operation, with its owning type alone:
- Constructs are complete with their rule visible, every member serves the rule
- Locals state a type only where inference loses a fact, prose beside the snippet names each undeclared placeholder member
- Snippets show one shape each and retain every supported form
- Names keep one shape within a file
- Code snippets follow their language's native formatter and project settings, output copied from a tool keeps its spacing in a `text` fence

Tables hold decision values; explanations stay in section text:
- Headers use at most 2 words; cells hold values, identifiers, or short phrases without articles, periods, or semicolons
- Cells open with a capital letter, except backticked identifiers and literal words
- Constant columns move to the lead-in
- Rows exceeding 150 columns lose narration or redundant columns

Tables use bracket headers and an `[INDEX]` column:

```markdown
| [INDEX] | [FLAG]    | [EFFECT]                        |
| :-----: | :-------- | :------------------------------ |
|  [01]   | `--force` | Deletes rows absent from source |
```

## [05]-[COMMENTS]

Code files hold section dividers and tool directives alone, laid out by the file organization of the project instructions. Comments in config files and Markdown state intent or constraint their content cannot show:
- Sentences stay whole within language line length; intent needing another line goes
- Consecutive full-line comments merge into one, a comment that repeats its content goes
- Inline comments stay and get the same removals
- Comments naming a value's ported source go once the source leaves the repository or names a file the repository does not hold
- Structured doc comments, commented-out configuration templates, tool directives, and a copyright or SPDX notice a store reads keep their form
- Doc summaries state returns or behavior without repeating member names; remarks keep one fact per sentence
- Program text an agent reads (results, logs, failures) holds lowercase `label: value` facts one per line, under word rules of this skill
- Interface text, descriptions, and prompts a program sends a model are prose held to this skill
- Commit subjects open `<type>(<project>): ` with an imperative subject, `!` before the colon marks a breaking change
- Commit and pull request bodies state past facts
- Commit types mark behavior: `feat` adds, `fix` corrects, `refactor` reworks, and `perf` improves performance
- Changes with no product behavior use `build`, `ci`, `docs`, `test`, `style`, or `chore`
- Commit scopes use the project name the workspace declares. Omit the scope for changes spanning projects
- When a comment conceals an incorrect call, distinguish the code defect from a wording problem

## [06]-[PROCESS]

Read the passage in context and trace its technical claims to their source. Rewrite the owning sentences and preserve the facts readers act on. Extend an existing rule when a new case shares its cause.

When formatting is in scope, the execution owner applies it to the combined edits. `scripts/prose.py` reads tracked Markdown and source files under the given paths, defaulting to the working folder. It skips files marked `linguist-generated` and Markdown after a top-level `<!-- timeline -->` marker.

Formatting normalizes Markdown blocks, tables, and dividers while preserving literal content. Diagnostics cover wording, comment forms, section order, and list items or table rows over 150 columns.

Runs report findings at their lines on disk, and `--fix` writes fixes and reports remaining findings:

```bash
uv run --no-config --locked --script scripts/prose.py [--fix] [<path>...]
```
