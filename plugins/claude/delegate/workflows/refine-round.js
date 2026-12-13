export const meta = {
    name: 'refine-round',
    description: 'One round refining guidance from code rebuilt to it: per file a writer and an adversary rebuild for one focus, Claude, Codex, and Antigravity trace each shortfall to the guidance line behind it, one agent lands the edits',
    whenToUse: 'Guidance (docs, skill folders, memory files) that steers code, the files to rebuild against it, and the principle to rebuild for; args { guidance, files, focus }',
    phases: [
        { title: 'Rebuild', detail: 'per file: a writer rebuilds for the focus, an adversary rebuilds further, no barrier between files' },
        { title: 'Review', detail: 'Claude, Codex, and Antigravity each score every file and trace each shortfall to a guidance line' },
        { title: 'Land', detail: 'one agent lands the edits inside the guidance and returns the rest' },
    ],
};

// --- [CONSTANTS] --------------------------------------------------------------------------

const { guidance, files, focus } = args;

const GUIDANCE = guidance.join(', ');

const READ = `Read in full, every file under a folder: ${GUIDANCE}.`;

const INTENT = `Each guidance file states its purpose in its opening, a skill in its frontmatter description and a doc in its title and first paragraph, and \`git log --format=%s -- <path>\` shows what its past edits served. A file keeps that purpose and its form: an inventory stays an inventory, a table a table, a form guide a form guide, and the focus sharpens it within that purpose.`;

const RULES = `- Focus: ${focus}
- Code is expression-oriented: `match`, combinators, folds, and pipelines decide and repeat, and `if`/`else`, loops, `let mut`, early returns, and statement-shaped branches appear only in the call that performs IO at a system boundary.
- Capability only grows: every operation, case, option, and setting stays reachable, read today or not, and half-built features get finished; a type, member, or parameter restating another's facts goes.
- Lines, declarations, and exports fall because logic is rebuilt over fewer, richer types named in the field's terms, never through an extracted helper, moved code, joined lines, an \`if\` turned ternary, renamed exports, or a placeholder record standing in for a union.
- Jobs and values a language, package, host, or caller performs or states come from its member, strings never decide behavior, and no pass or allocation is extra.
- Literals a reader could change (paths, names, versions, sizes, counts, limits) are variables or values derived from their owner, a default stated only where no owner holds one.
- A changed export takes each consumer in the same edit.
- Git state stays as it is: the diff against HEAD is the record the next agent reads.`;

const SHAPE = `- A skill's SKILL.md carries the content most work under the skill needs, written out, and its H1 block names each reference with when to load it; no section restates or routes to a reference, and each reference serves one focused need. Frontmatter and description stay.
- A doc keeps its section skeleton.
- Each fact sits once, stated as what to write, with no repository, product, project, or path names, no links, citations, or version notes, and no coined terms.`;

// --- [MODELS] -----------------------------------------------------------------------------

const text = { type: 'string' };
const number = { type: 'number' };
const list = (items) => ({ type: 'array', items });
const strict = (properties) => ({ type: 'object', additionalProperties: false, required: Object.keys(properties), properties });

const EDIT = strict({ path: text, old: text, new: text, evidence: text });
const WRITTEN = strict({ lines: text, loaded: list(text) });
const LANE = strict({ score: number, lines: text, loaded: list(text), misses: list(strict({ at: text, left: text, cause: text })) });
const REPORT = strict({
    scores: list(strict({ file: text, score: number, why: text })),
    edits: list(EDIT),
    code: list(strict({ at: text, defect: text, fix: text })),
});
const HOSTED = strict({ dir: text });
const LANDED = strict({
    scores: list(strict({ file: text, claude: number, codex: number, antigravity: number })),
    landed: list(strict({ path: text, edit: text, from: list(text) })),
    outside: list(EDIT),
    rejected: list(strict({ edit: text, why: text })),
    code: list(text),
});

// --- [COMPOSITION] ------------------------------------------------------------------------

const lanes = await pipeline(
    files,
    (file) =>
        agent(
            `Rebuild ${file} for this round's focus. ${READ} Then read ${file} in full and rebuild every site the focus reaches into the forms the guidance states, with the newest language and package members.
${RULES}

Return the line counts before and after, and the path of every instruction file you read or had loaded for you (project and user instructions, memory, skills, references, docs).`,
            { label: `write:${file}`, phase: 'Rebuild', schema: WRITTEN },
        ),
    (written, file) =>
        agent(
            `Rebuild ${file} further for this round's focus. A writer rebuilt it: \`git show HEAD:${file}\` is the original and \`git diff -- ${file}\` the writer's work, and the writer read ${written?.loaded.join(', ') ?? 'an unreported set of instruction files'}.
${READ} Then read the original, the diff, and the file in full, and rebuild wherever the writer stopped short or went wrong: sites the focus reaches left, surface added, a reduction faked, strings deciding behavior, hardcoded values, extra passes, members that delete code and were missed, behavior or consumer breaks.
${RULES}

Return the writer's score out of 10, the line counts of original, writer, and final, the path of every instruction file you read, and each miss: \`at\` its file:line, \`left\` what the writer wrote, \`cause\` the instruction line that led there or failed to lead away, as path:line with the line quoted, or "absent from" the guidance file that should state it.`,
            { label: `adversary:${file}`, phase: 'Rebuild', schema: LANE },
        ).then((lane) => lane && { file, ...lane }),
).then((done) => done.filter(Boolean));

const brief = `Judge guidance by the code rebuilt from it. Edit no file and start no agent of your own.

Writers rebuilt each file below from the guidance for this round's focus, and adversaries rebuilt them further; their misses follow, each traced to an instruction line. ${READ} ${INTENT} Then read each file in full with \`git diff -- <file>\`, and each other instruction file the agents read where a miss traces to it: ${[...new Set(lanes.flatMap((lane) => lane.loaded))].filter((path) => !guidance.includes(path)).join(', ') || 'none'}.
- Focus: ${focus}
- scores: each file out of 10 against the focus and the guidance, with what holds it below 10.
- edits: each defect, miss, or weaker form traced to its cause as one exact replacement: \`path\` the instruction file, \`old\` text copied from it that occurs once there and covers a whole line, bullet, or code fence, \`new\` its replacement or empty to cut, \`evidence\` each file:line it answers. ${GUIDANCE} are refined in depth around the focus: a form the code reached that they lack, a line the code showed wrong, vague, or buried, overlap merged, surface or restated content cut. Every other instruction file changes only at a line a miss traces to. New text states the form positively and completely, and names only members the installed packages and language declare.
- code: each defect still in the files, at file:line, with the rebuilt form.
${SHAPE}

Files: ${files.join(', ')}

Misses:
${JSON.stringify(
    lanes.map(({ file, misses }) => ({ file, misses })),
    null,
    1,
)}`;

const [claude, hosted] = await parallel([
    () => agent(brief, { label: 'review:claude', phase: 'Review', model: 'fable', effort: 'xhigh', schema: REPORT }),
    () =>
        agent(
            `Run the Codex and Antigravity reviews and return their folder.
1. \`mktemp -d\` gives the folder d. Write into it, verbatim: brief.md holding the text between the BRIEF lines, schema.json the text between the SCHEMA lines, and run.sh the text between the RUN lines.
2. Run \`perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' sh <d>/run.sh </dev/null >/dev/null 2>&1 &\` in the foreground, which detaches the run into its own session so it outlives you.
Return d.
RUN
d=$(dirname "$0"); echo $$ > "$d/pid"
timeout 90m codex exec --sandbox read-only -m gpt-6.2-sol -c model_reasoning_effort='"xhigh"' -c service_tier='"default"' --output-schema "$d/schema.json" -o "$d/codex.json" - <"$d/brief.md" >/dev/null 2>"$d/codex.log" || rm -f "$d/codex.json" &
timeout 70m agy -p "$(cat "$d/brief.md")" --disable-slash-commands --model gemini-4-neon --effort xhigh --output-format json --print-timeout 60m --json-schema "$d/schema.json" --settings '{"permissions":{"deny":["write_file(*)"]}}' >"$d/antigravity.json" 2>"$d/antigravity.log" || rm -f "$d/antigravity.json" &
wait
RUN
BRIEF
${brief}
BRIEF
SCHEMA
${JSON.stringify(REPORT)}
SCHEMA`,
            { label: 'review:codex+antigravity', phase: 'Review', model: 'haiku', effort: 'low', schema: HOSTED },
        ),
]);

const land = await agent(
    `Land this round's review of ${GUIDANCE}. Writers and adversaries rebuilt ${files.join(', ')} for its focus, and three reviewers scored the code and traced each shortfall to exact edits: Claude's report is below, and ${
        hosted?.dir ? `Codex's is ${hosted.dir}/codex.json, and Antigravity's is \`.structured_output\` at ${hosted.dir}/antigravity.json when \`.status\` is \`SUCCESS\`; both are written once \`timeout 590 caffeinate -w "$(cat ${hosted.dir}/pid)"\`, run in the foreground and again each time it exits 124, exits with any other status (delete ${hosted.dir} when done)` : 'the Codex and Antigravity runs failed'
    }. A missing or empty report is named in your return, and the rest stand.

Load writing:prose and write every guidance edit by its process: each line one plain point, rebuilt in place rather than extended or split. ${READ} ${INTENT} Then read each file in full with \`git diff -- <file>\`, and the three reports.
- Focus: ${focus}
- Land each edit to ${GUIDANCE}, merging overlapping edits into the strongest wording. Reject an edit that names a repository, product, project, or path, coins a term, restates a default or another line, rewords without changing what an agent writes, frames negatively, or moves a file off its purpose or form.
- An edit to any other file returns in \`outside\`, merged and unapplied.
${SHAPE}
- Fix each code defect under these rules:
${RULES}

Return each reviewer's score per file, each landed edit with its path and the reviewers behind it, each outside edit, each rejected edit with its reason, and each code fix at file:line.

Claude's report:
${JSON.stringify(claude, null, 1)}`,
    { label: 'land', phase: 'Land', effort: 'xhigh', schema: LANDED },
);

return { lanes: lanes.map(({ file, score, lines }) => ({ file, score, lines })), land };
