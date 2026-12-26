export const meta = {
    name: 'refine-round',
    description: 'Writers and adversaries refine each file, Claude, Codex and Antigravity trace misses to guidance, then an editor updates the guidance alongside code fixes',
    whenToUse: 'Refine docs, skills or memory from code rebuilt to one focus. Pass { guidance, files, focus, base } with the starting commit in base.',
    phases: [
        { title: 'Write', detail: 'per file a writer rebuilds for the focus, no barrier between files' },
        { title: 'Adversary', detail: 'per written or fixed file an adversary rebuilds further and traces each miss to its instruction line', model: 'fable' },
        { title: 'Review', detail: 'Claude, Codex, and Antigravity each judge every file and trace each shortfall to a guidance line', model: 'fable' },
        { title: 'Guidance', detail: 'one agent applies the merged guidance edits and commits them', model: 'fable' },
        { title: 'Fix', detail: 'per file with code defects a fixer rebuilds each defect and commits the file' },
    ],
};

// --- [VALUES] --------------------------------------------------------------------------

const { guidance, files, focus, base } = args;
const instructions = `Read all of ${guidance.join(', ')} in full, including every file under each folder. Focus on ${focus}.`;
const principles = `Use functional expressions. Derive decisions from the data model, algebra and collection operations. Keep effects at the host boundary. Preserve every capability, option and setting. Use the newest language, package and host APIs for their own work. Get paths, names, versions, sizes and limits from their owner or a parameter. Reduce public concepts by sharing the operation and parameterizing its variation. Change every consumer with its export.`;
const guidanceForm = `Preserve each document's structure and purpose. Use its title and opening, a skill's frontmatter and \`git log --format=%s -- <path>\` to identify that purpose. Keep skill frontmatter intact. Put common instructions in SKILL.md and list each focused reference with its use under the H1. Remove repeated or routing sections.
State each fact once as direct guidance. Omit repository, product, project and path names, links, citations, version notes and coined terms. Keep snippets consistent with the installed APIs, inference and lint rules. Replace permission for a statement form with the expression a reader needs, or delete the line.`;

// --- [TYPES] ---------------------------------------------------------------------------

const choice = (values) => ({ type: 'string', enum: values });
const list = (items) => ({ type: 'array', items });
const object = (properties) => ({ type: 'object', additionalProperties: false, required: Object.keys(properties), properties });

const line = { type: 'integer', minimum: 1 };
const text = { type: 'string' };

const location = { file: choice(files), line };
const adversarySchema = object({
    misses: list(
        object({ line, kind: choice(['site-left', 'surface-added', 'fake-reduction', 'statement-form', 'deciding-string', 'hardcoded-value', 'extra-pass', 'missed-member', 'consumer-break', 'capability-lost']), left: text, cause: object({ path: text, line: { anyOf: [line, { type: 'null' }] }, quote: text }) }),
    ),
});
const reviewSchema = object({ files: list(object({ file: location.file, verdict: choice(['improved', 'reshuffled', 'regressed']) })), edits: list(object({ path: text, old: text, new: text, evidence: list(object(location)) })), code: list(object({ ...location, defect: text, fix: text })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const commit = (hunks) => `Commit only ${hunks} with a conventional subject. Use \`git diff -U0 -- <path>\` filtered to those hunks and \`git apply --cached --unidiff-zero\` with an isolated index. Other sessions edit the same paths.`;

const adversary = (file, source, options) =>
    agent(
        `${instructions} Read \`git diff ${base} -- ${file}\` and the entire file. ${source} Rebuild every missed site and strengthen each weak choice.
${principles}
Leave edits in the working tree without committing.`,
        { phase: 'Adversary', model: 'fable', effort: 'xhigh', ...options },
    );

const review = async (brief) => {
    const label =
        focus
            .toLowerCase()
            .match(/[0-9a-z]+/gv)
            ?.join('-')
            .slice(0, 40) ?? '';
    const fingerprint = [...files.join('\n')].reduce((hash, char) => (hash * 31 + char.charCodeAt(0)) >>> 0, 7);
    const out = `.artifacts/delegate/refine-round/${label}-${fingerprint.toString(36)}`;
    const hosted = (name, command, answer, input = () => '') => {
        const path = `${out}/${name}`;
        const launch = `mkdir -p ${out} && ${input(path)}echo $$ >${path}.pid && exec 2>${path}.log ${command(path)}`;
        return [
            name,
            () =>
                agent(
                    `Run the ${name} review and return its report.
1. Run this command with Bash and \`run_in_background\`, copied exactly:
${launch}
2. Load Monitor through ToolSearch and arm it with \`timeout_ms\` 1800000 on \`until ! kill -0 "$(cat ${path}.pid)" 2>/dev/null; do sleep 5; done\`, arming it again each time it expires, until it reports the exit.
3. Return \`report\` as ${answer(path)}, or null when the run left no report.`,
                    { label: `review:${name}`, phase: 'Review', model: 'haiku', effort: 'low', schema: object({ report: { anyOf: [reviewSchema, { type: 'null' }] } }) },
                ).then((result) => result?.report),
        ];
    };

    const schema = JSON.stringify(reviewSchema);
    const reviewers = [
        ['claude', () => agent(brief, { label: 'review:claude', phase: 'Review', model: 'fable', effort: 'high', schema: reviewSchema })],
        hosted(
            'codex',
            (path) => `codex exec --ephemeral -s read-only -m gpt-6.1-sol --output-schema /dev/fd/3 -o ${path}.json - >/dev/null <<'BRIEF' 3<<'SCHEMA'\n${brief}\nBRIEF\n${schema}\nSCHEMA`,
            (path) => `the JSON in ${path}.json`,
        ),
        hosted(
            'antigravity',
            (path) => `agy -p "$(cat ${path}.md)" --disable-slash-commands --model gemini-4-neon --effort xhigh --output-format json --print-timeout 60m --json-schema '${schema.replaceAll("'", String.raw`'\''`)}' --settings '{"permissions":{"deny":["write_file(*)"]}}' >${path}.json\n${brief}\nBRIEF`,
            (path) => `\`.structured_output\` of ${path}.json when its \`.status\` is \`SUCCESS\``,
            (path) => `cat >${path}.md <<'BRIEF' && `,
        ),
    ];
    const results = await parallel(reviewers.map(([, run]) => run));
    return reviewers.map(([by], index) => {
        const report = results[index];
        const verdicts = new Map((report?.files ?? []).toReversed().map(({ file, verdict }) => [file, verdict]));
        return { by, report, verdicts };
    });
};

const merge = (edits) => {
    const groupLines = ([path, changes]) =>
        Array.from(
            Map.groupBy(changes, (change) => change.old),
            ([old, group]) => ({ path, old, reviewers: new Set(group.map(({ by }) => by)).size, proposals: group.map(({ by, new: replacement, evidence }) => ({ by, new: replacement, evidence })) }),
        );
    return [...Map.groupBy(edits, (edit) => edit.path)].flatMap(groupLines);
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [REBUILDS]

const lanes = await pipeline(
    files,
    (file) =>
        agent(
            `${instructions} Then read ${file} in full and rebuild every site the focus reaches. ${principles}
Leave edits in the working tree without committing. Return the paths of every instruction you read or had loaded, including project and user instructions, memory, skills, references and docs.`,
            { label: `write:${file}`, phase: 'Write', schema: object({ loaded: list(text) }) },
        ),
    (written, file) =>
        adversary(
            file,
            `The writer started from \`git show ${base}:${file}\` and read ${written?.loaded.join(', ') ?? 'an unreported set of instruction files'}. For each miss, give the final line, its kind, what the writer left and the instruction behind it. Identify the cause by relative path, line and exact quote. For a missing rule give a null line and the absent rule.`,
            { label: `adversary:${file}`, schema: adversarySchema },
        ).then((lane) => lane && { file, ...lane }),
).then((done) => done.filter(Boolean));

const misses = lanes.flatMap((lane) => lane.misses);
const roots = guidance.map((root) => root.replace(/(?<!\/)\/+$/v, '').replace(/^\.\//v, ''));
const owned = (path) => {
    const relative = path.replace(/^\.\//v, '');
    return roots.some((root) => root === '.' || relative === root || relative.startsWith(`${root}/`));
};
log(`misses: ${[...Map.groupBy(misses, (miss) => miss.kind)].map(([kind, found]) => `${kind} ${found.length}`).join(', ') || 'none'}`);

// --- [REVIEWS]

const reports =
    await review(`Judge the guidance by the code a writer and adversary rebuilt. Read only, without delegation. ${instructions} Read each file in full with \`git diff ${base} -- <file>\` and each additional cited instruction at ${[...new Set(misses.map(({ cause }) => cause.path))].filter((path) => !owned(path)).join(', ') || 'no additional paths'}.
${principles}
${guidanceForm}

Return a verdict for every file against the focus and instructions. Trace each shortfall to its instruction. For each edit supply the relative path, a unique exact old line, bullet or code fence, its complete replacement or empty for deletion, and evidence by file and line. Refine the named guidance in depth, including better forms the code reached. Limit other instruction edits to lines a miss cites. For remaining code defects give the file, line, defect and concrete fix.

Files: ${files.join(', ')}
Misses:
${JSON.stringify(lanes)}`);
const missing = reports.filter(({ report }) => !report).map(({ by }) => by);
log(`missing reviewers: ${missing.join(', ') || 'none'}`);

// --- [EDITS]

const collect = (read) => reports.filter(({ report }) => report).flatMap(({ by, report }) => read(report).map((item) => ({ ...item, by })));
const edits = Map.groupBy(merge(collect((report) => report.edits)), ({ path }) => owned(path));
const revise =
    ([, changes]) =>
    () =>
        agent(
            `${instructions} Apply the guidance edits below with writing:prose. Read the target section and use Edit to rebuild each line in place. Merge proposals into the strongest wording, drop redundant restatements and keep each fact at its source. Restrict edits to the named guidance while fixers handle ${files.join(', ')}.
${guidanceForm}
${commit('your hunks in tracked files')}

Edits:
${JSON.stringify(changes)}`,
            { label: 'edit:guidance', phase: 'Guidance', model: 'fable', effort: 'xhigh' },
        );
const fix = () =>
    pipeline(
        [
            ...Map.groupBy(
                collect((report) => report.code),
                ({ file }) => file,
            ),
        ],
        ([file, defects]) =>
            agent(
                `${instructions} Read \`git diff ${base} -- ${file}\` and ${file} in full. Rebuild each remaining defect below. ${principles}
${commit(`the round's hunks in ${file}, including the changes since ${base} and your fixes`)}

Defects:
${JSON.stringify(defects)}`,
                { label: `fix:${file}`, phase: 'Fix' },
            ),
        (_, [file]) => adversary(file, 'A fixer addressed reviewer findings.', { label: `adversary:fix:${file}` }),
    );

await parallel([
    ...edits
        .entries()
        .filter(([inScope]) => inScope)
        .map(revise),
    fix,
]);

// --- [RESULT]

return { verdicts: files.map((file) => ({ file, ...Object.fromEntries(reports.map(({ by, verdicts }) => [by, verdicts.get(file) ?? null])) })), outside: edits.get(false) ?? [], missing, paths: { code: files, guidance: [...new Set((edits.get(true) ?? []).map(({ path }) => path))] } };
