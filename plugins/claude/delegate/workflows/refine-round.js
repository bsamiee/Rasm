export const meta = {
    name: 'refine-round',
    description: 'One round refining guidance from code rebuilt to it: per file a writer and an adversary rebuild for one focus, Claude, Codex, and Antigravity trace each shortfall to the guidance line behind it, then one agent edits the guidance while per file a fixer and an adversary rebuild each code defect',
    whenToUse: 'Guidance (docs, skill folders, memory files) that steers code, the files to rebuild against it, the principle to rebuild for, and the commit the round starts from; args { guidance, files, focus, base }',
    phases: [
        { title: 'Write', detail: 'per file a writer rebuilds for the focus, no barrier between files' },
        { title: 'Adversary', detail: 'per written or fixed file an adversary rebuilds further and traces each miss to its instruction line', model: 'fable' },
        { title: 'Review', detail: 'Claude, Codex, and Antigravity each judge every file and trace each shortfall to a guidance line', model: 'fable' },
        { title: 'Guidance', detail: 'one agent applies the merged guidance edits and commits them', model: 'fable' },
        { title: 'Fix', detail: 'per file with code defects a fixer rebuilds each defect and commits the file' },
    ],
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const { guidance, files, focus, base } = args;

const REVIEWERS = ['claude', 'codex', 'antigravity'];
const OUT = `.artifacts/delegate/refine-round/${Array.from(focus.toLowerCase().matchAll(/[a-z0-9]+/gu), ([word]) => word)
    .join('-')
    .slice(0, 40)}-${[...files.join('\n')].reduce((hash, char) => (hash * 31 + char.charCodeAt(0)) >>> 0, 7).toString(36)}`;

const READ = `Read in full, every file under a folder: ${guidance.join(', ')}.`;

const INTENT = `Each guidance file states its purpose in its opening, a skill in its frontmatter description and a doc in its title and first paragraph, and \`git log --format=%s -- <path>\` shows what its past edits served. The focus rebuilds lines within that purpose and form: an inventory stays an inventory, a table a table, a form guide a form guide.`;

const RULES = `- Focus: ${focus}
- Code is functional and expression-oriented: \`match\`, combinators, folds, and pipelines decide and repeat. Trading one statement shape for another (ternary, wrapped \`if\`, guard), and a flag renamed into a two-item type whose call sites still branch on it, reduce nothing.
- Capability only grows: every operation, case, option, and setting stays reachable, read today or not.
- Literals a reader could change (paths, names, versions, sizes, counts, limits) come from their owner or a parameter, and each job a language, package, or host performs comes from its newest member at full depth.
- A changed export takes each consumer in the same edit.`;

const SHAPE = `- A skill's SKILL.md carries the content most work under the skill needs, written out, and its H1 block names each reference with when to load it; no section restates or routes to a reference, and each reference serves one focused need. Frontmatter and description stay.
- A doc keeps its section skeleton.
- Each fact sits once, stated as what to write, with no repository, product, project, or path names, no links, citations, or version notes, and no coined terms.`;

const EDITS = `New text states the form positively and completely, each snippet matching the installed declarations (signature, inference, semantics) and the workspace lint configuration (disallowed methods, analyzer rules). A line permitting a statement form is cut, with nothing in its place unless a reader needs the expression form.`;

const COUNTS = `Counts come from \`ast-grep outline <file> --view expanded\`: its declarations and exports, and statements as each \`if\`, \`else\`, \`switch\`, loop, mutable binding, early return, and statement-bodied branch the file holds.`;

const HOLD = 'Commit nothing: the working tree is the record the next agent reads.';

const COMMIT = (hunks) => `Commit ${hunks} alone with a conventional subject: \`git diff -U0 -- <path>\` filtered to those hunks, applied with \`git apply --cached --unidiff-zero\`, and committed from an index holding nothing else, as other sessions edit the same files.`;

// --- [MODELS] --------------------------------------------------------------------------

const text = { type: 'string' };
const count = { type: 'integer', minimum: 0 };
const line = { type: 'integer', minimum: 1 };
const choice = (values) => ({ type: 'string', enum: values });
const list = (items) => ({ type: 'array', items });
const strict = (properties) => ({ type: 'object', additionalProperties: false, required: Object.keys(properties), properties });

const COUNT = strict({ statements: count, declarations: count, exports: count });
const AT = { file: choice(files), line };
const WRITTEN = strict({ before: COUNT, after: COUNT, loaded: list(text) });
const LANE = strict({
    after: COUNT,
    misses: list(
        strict({ line, kind: choice(['site-left', 'surface-added', 'fake-reduction', 'statement-form', 'deciding-string', 'hardcoded-value', 'extra-pass', 'missed-member', 'consumer-break', 'capability-lost']), left: text, cause: strict({ path: text, line: { anyOf: [line, { type: 'null' }] }, quote: text }) }),
    ),
});
const REPORT = strict({
    files: list(strict({ file: AT.file, verdict: choice(['improved', 'reshuffled', 'regressed']), statements: count })),
    edits: list(strict({ path: text, old: text, new: text, evidence: list(strict(AT)) })),
    code: list(strict({ ...AT, defect: text, fix: text })),
});
const HOSTED = strict({ report: { anyOf: [REPORT, { type: 'null' }] } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const inside = (path) => guidance.some((root) => `/${path}/`.includes(`/${root.replace(/(?<!\/)\/+$/u, '')}/`));

// --- [COMPOSITION] ---------------------------------------------------------------------

const lanes = await pipeline(
    files,
    (file) =>
        agent(
            `Rebuild ${file} for this round's focus. ${READ} Then read ${file} in full and rebuild every site the focus reaches into the forms the guidance states.
${RULES}
- ${HOLD}

Return the file's counts before your edit and after it, and the path of every instruction file you read or had loaded for you (project and user instructions, memory, skills, references, docs). ${COUNTS}`,
            { label: `write:${file}`, phase: 'Write', schema: WRITTEN },
        ),
    (written, file) =>
        agent(
            `Rebuild ${file} further for this round's focus. A writer rebuilt it from \`git show ${base}:${file}\`, \`git diff ${base} -- ${file}\` is the writer's work, and the writer read ${written?.loaded.join(', ') ?? 'an unreported set of instruction files'}.
${READ} Then read the diff and the file in full, and rebuild wherever the writer stopped short or went wrong.
${RULES}
- ${HOLD}

Return the file's counts after your rebuild, and each miss: \`line\` in the final file, \`kind\`, \`left\` what the writer wrote, and \`cause\` the instruction line that led there or failed to lead away, as \`path\` relative to the working folder with \`line\` and \`quote\` the line, or \`line\` null and \`quote\` the rule \`path\` lacks. ${COUNTS}`,
            { label: `adversary:${file}`, phase: 'Adversary', model: 'fable', effort: 'xhigh', schema: LANE },
        ).then((lane) => lane && { file, misses: lane.misses, counts: { before: written?.before ?? null, writer: written?.after ?? null, final: lane.after } }),
).then((done) => done.filter(Boolean));

log(
    `misses: ${
        Object.entries(
            Object.groupBy(
                lanes.flatMap(({ misses }) => misses),
                ({ kind }) => kind,
            ),
        )
            .map(([kind, found]) => `${kind} ${found.length}`)
            .join(', ') || 'none'
    }`,
);

const brief = `Judge guidance by the code rebuilt from it. Edit no file and start no agent of your own.

Writers rebuilt each file below from the guidance for this round's focus, and adversaries rebuilt them further; their misses follow, each traced to an instruction line. ${READ} ${INTENT} Then read each file in full with \`git diff ${base} -- <file>\`, and each other instruction file a miss cites: ${
    [...new Set(lanes.flatMap(({ misses }) => misses.map(({ cause }) => cause.path)))].filter((path) => !inside(path)).join(', ') || 'none'
}.
${RULES}
- files: each file's verdict against the focus and the guidance (improved, reshuffled, or regressed) and the statements it still holds. ${COUNTS}
- edits: each defect, miss, or weaker form traced to its cause as one exact replacement: \`path\` the instruction file relative to the working folder, \`old\` text copied from it that occurs once there and covers a whole line, bullet, or code fence, \`new\` its whole rebuilt replacement or empty to cut, \`evidence\` each file and line it answers. ${guidance.join(', ')} are refined in depth around the focus: a form the code reached that they lack, a line the code showed wrong, vague, or buried, overlap merged, surface or restated content cut. Every other instruction file changes only at a line a miss cites. ${EDITS}
- code: each defect still in the files, at its file and line, with the rebuilt form.
${SHAPE}

Files: ${files.join(', ')}

Misses:
${JSON.stringify(
    lanes.map(({ file, misses }) => ({ file, misses })),
    null,
    1,
)}`;

const reports = Object.fromEntries(
    await parallel([
        () => agent(brief, { label: 'review:claude', phase: 'Review', model: 'fable', effort: 'high', schema: REPORT }),
        ...[
            {
                name: 'codex',
                command: (prompt) => `mkdir -p ${OUT} && echo $$ >${OUT}/codex.pid && exec codex exec --ephemeral -s read-only -m gpt-6.2-sol --output-schema /dev/fd/3 -o ${OUT}/codex.json - >/dev/null 2>${OUT}/codex.log <<'BRIEF' 3<<'SCHEMA'\n${prompt}\nBRIEF\n${JSON.stringify(REPORT)}\nSCHEMA`,
                answer: `the JSON in ${OUT}/codex.json`,
            },
            {
                name: 'antigravity',
                command: (prompt) =>
                    `mkdir -p ${OUT} && cat >${OUT}/antigravity.md <<'BRIEF' && echo $$ >${OUT}/antigravity.pid && exec agy -p "$(cat ${OUT}/antigravity.md)" --disable-slash-commands --model gemini-4-neon --effort xhigh --output-format json --print-timeout 60m --json-schema '${JSON.stringify(REPORT)}' --settings '{"permissions":{"deny":["write_file(*)"]}}' >${OUT}/antigravity.json 2>${OUT}/antigravity.log\n${prompt}\nBRIEF`,
                answer: `\`.structured_output\` of ${OUT}/antigravity.json when its \`.status\` is \`SUCCESS\``,
            },
        ].map(
            ({ name, command, answer }) =>
                () =>
                    agent(
                        `Run the ${name} review and return its report.
1. Run this command with Bash and \`run_in_background\`, copied exactly:
${command(brief)}
2. Load Monitor through ToolSearch and arm it with \`timeout_ms\` 1800000 on \`until ! kill -0 "$(cat ${OUT}/${name}.pid)" 2>/dev/null; do sleep 5; done\`, arming it again each time it expires, until it reports the exit.
3. Return \`report\` as ${answer}, or null when the run left no report.`,
                        { label: `review:${name}`, phase: 'Review', model: 'haiku', effort: 'low', schema: HOSTED },
                    ).then((hosted) => hosted?.report ?? null),
        ),
    ]).then((done) => REVIEWERS.map((name, at) => [name, done[at] ?? null])),
);

const missing = REVIEWERS.filter((name) => reports[name] === null);

log(`missing reviewers: ${missing.join(', ') || 'none'}`);

const edits = Object.groupBy(
    Object.entries(
        Object.groupBy(
            REVIEWERS.flatMap((by) => (reports[by]?.edits ?? []).map((edit) => ({ ...edit, by }))),
            ({ path }) => path,
        ),
    ).flatMap(([path, proposed]) =>
        Object.entries(Object.groupBy(proposed, ({ old }) => old)).map(([old, group]) => ({
            path,
            old,
            reviewers: new Set(group.map(({ by }) => by)).size,
            proposals: group.map(({ by, new: rebuilt, evidence }) => ({ by, new: rebuilt, evidence })),
        })),
    ),
    ({ path }) => (inside(path) ? 'guidance' : 'outside'),
);

await parallel([
    () =>
        edits.guidance
            ? agent(
                  `Apply this round's guidance edits to ${guidance.join(', ')}. Writers and adversaries rebuilt ${files.join(', ')} for its focus, and reviewers traced each shortfall to the edits below, each with the reviewers behind it. Load writing:prose and write every edit by its process. ${READ} ${INTENT}
- Focus: ${focus}
- Read each target section before editing it, and apply each edit with Edit, rebuilding its whole line in place, never appending a clause or copying the fact into a sibling file.
- Merge proposals for one line into the strongest wording, and reject one that names a repository, product, project, or path, coins a term, restates a default or another line, rewords without changing what an agent writes, or moves a file off its purpose or form.
- ${EDITS}
- Guidance alone takes your edits, as fixers rebuild the code.
${SHAPE}
- ${COMMIT('your hunks in tracked files')}

Edits:
${JSON.stringify(edits.guidance, null, 1)}`,
                  { label: 'edit:guidance', phase: 'Guidance', model: 'fable', effort: 'xhigh' },
              )
            : null,
    () =>
        pipeline(
            Object.entries(
                Object.groupBy(
                    REVIEWERS.flatMap((by) => (reports[by]?.code ?? []).map((defect) => ({ ...defect, by }))),
                    ({ file }) => file,
                ),
            ),
            ([file, defects]) =>
                agent(
                    `Fix ${file}: a writer and an adversary rebuilt it for this round's focus (\`git diff ${base} -- ${file}\`), and reviewers found the defects below in it. ${READ} Then read the diff and the file in full and rebuild each defect site into its fixed form.
${RULES}
- ${COMMIT(`the round's hunks in ${file}, those of \`git diff ${base} -- ${file}\` and yours,`)}

Defects:
${JSON.stringify(defects, null, 1)}`,
                    { label: `fix:${file}`, phase: 'Fix' },
                ),
            (_, [file]) =>
                agent(
                    `Rebuild ${file} further for this round's focus. A fixer rebuilt reviewer defects in it, and \`git diff ${base} -- ${file}\` holds the round's work. ${READ} Then read the diff and the file in full, and rebuild wherever the fixer stopped short or went wrong.
${RULES}
- ${HOLD}`,
                    { label: `adversary:fix:${file}`, phase: 'Adversary', model: 'fable', effort: 'xhigh' },
                ),
        ),
]);

return {
    scores: files.map((file) => ({
        file,
        counts: lanes.find((lane) => lane.file === file)?.counts ?? null,
        ...Object.fromEntries(REVIEWERS.map((name) => [name, (reports[name]?.files ?? []).filter((judged) => judged.file === file).map(({ verdict, statements }) => ({ verdict, statements }))[0] ?? null])),
    })),
    outside: edits.outside ?? [],
    missing,
    paths: { code: files, guidance: [...new Set((edits.guidance ?? []).map(({ path }) => path))] },
};
