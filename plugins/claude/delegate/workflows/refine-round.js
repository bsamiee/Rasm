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
const read = `Read all of ${guidance.join(', ')} in full, including every file under each folder. Focus on ${focus}. Use functional expressions and derive decisions from data, algebra and collection operations. Keep effects at the host boundary. Preserve every capability. Use the newest APIs. Derive values from their owner or a parameter. Prefer one directly usable export per library file by parameterizing the shared operation. Keep its private steps together and update all consumers.`;
const guidanceForm = `Preserve each file’s purpose and structure. Read its title and opening, skill frontmatter and \`git log --format=%s -- <path>\`. Keep skill frontmatter, put common instructions in SKILL.md and name each focused reference and its use under the H1. Remove repeated and routing sections. State each fact once as direct guidance. Omit repository, product, project and path names, links, citations, version notes and coined terms. Use installed API forms that agree with inference and lint rules. Replace permission for a statement with the expression a reader needs or delete the line.`;
const hold = 'Leave edits in the working tree without committing.';
const adversarial = { phase: 'Adversary', model: 'fable', effort: 'xhigh' };
const roots = guidance.map((path) => ({ root: path.replace(/(?<!\/)\/+$/v, '').replace(/^(?:\.\/)+/v, ''), guidance }));

// --- [TYPES] ---------------------------------------------------------------------------

const choice = (values) => ({ type: 'string', enum: values });
const list = (items) => ({ type: 'array', items });
const record = (properties) => ({ type: 'object', additionalProperties: false, required: Object.keys(properties), properties });
const text = { type: 'string' };
const line = { type: 'integer', minimum: 1 };
const optional = (schema) => ({ anyOf: [schema, { type: 'null' }] });
const missSchema = record({
    misses: list(record({ line, kind: choice(['site-left', 'surface-added', 'fake-reduction', 'statement-form', 'deciding-string', 'hardcoded-value', 'extra-pass', 'missed-member', 'consumer-break', 'capability-lost']), left: text, cause: record({ path: text, line: optional(line), quote: text }) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const commit = (scope) => `Commit only ${scope} with a conventional subject. Filter \`git diff -U0 -- <path>\` to those hunks and apply them with \`git apply --cached --unidiff-zero\` to an isolated index. Other sessions edit the same paths.`;
const rebuild = (file, work, options) => agent(`${read} Read ${file} in full.\n${work}`, options);
const diff = (file) => `Read \`git diff ${base} -- ${file}\`.`;
const owner = (path) => {
    const relative = path.replace(/^(?:\.\/)+/v, '');
    const parent = /(?:^|\/)\.\.(?:\/|$)/v;
    const local = !relative.startsWith('/') && !parent.test(relative);
    return roots.find(({ root }) => (root === '.' && local) || relative === root || (relative.startsWith(`${root}/`) && !parent.test(relative.slice(root.length + 1))))?.guidance;
};

const review = async (lanes) => {
    const found = files.map((file, index) => ({ file, misses: lanes[index]?.misses })).filter(({ misses }) => misses);
    const findings = found.flatMap(({ misses }) => misses);
    const summary = Array.from(
        Map.groupBy(findings, ({ kind }) => kind),
        ([kind, group]) => `${kind} ${group.length}`,
    );
    log(`misses: ${summary.join(', ') || 'none'}`);
    const cited = [...new Set(findings.map(({ cause }) => cause.path))].filter((path) => !owner(path));
    const brief = `Judge the guidance by the rebuilt code. Read only, without delegation. ${read}
Read each file in full with \`git diff ${base} -- <file>\` and each additional cited instruction at ${cited.join(', ') || 'no additional paths'}.
${guidanceForm}

Give each file a verdict against the focus and trace each shortfall to its instruction. For each edit give the relative path, an exact unique old line, bullet or code fence, its complete replacement or empty for deletion, and evidence by file and line. Refine named guidance in depth, including forms the code reached. Limit other edits to lines a miss cites. Give each remaining code defect by file, line, defect and concrete fix.
Files: ${files.join(', ')}
Misses:
${JSON.stringify(found)}`;

    const location = { file: choice(files), line };
    const reportSchema = record({ files: list(record({ file: location.file, verdict: choice(['improved', 'reshuffled', 'regressed']) })), edits: list(record({ path: text, old: text, new: text, evidence: list(record(location)) })), code: list(record({ ...location, defect: text, fix: text })) });
    const quote = (word) => `'${word.replaceAll("'", String.raw`'\''`)}'`;
    const words = focus.toLowerCase().match(/[0-9a-z]+/gv) ?? [];
    const fingerprint = Iterator.from(files.join('\n')).reduce((hash, char) => (hash * 31 + char.charCodeAt(0)) >>> 0, 7);
    const directory = `.artifacts/delegate/refine-round/${words.join('-').slice(0, 40)}-${fingerprint.toString(36)}`;
    const prompt = quote(brief);
    const format = quote(JSON.stringify(reportSchema));
    const hostedReport = record({ report: optional(reportSchema) });
    const hosted = (command, answer) => async (by) => {
        const path = `${directory}/${by}`;
        const result = await agent(
            `Run the ${by} review and return its report.
1. Run this command with Bash and \`run_in_background\`, copied exactly:
mkdir -p ${directory} && echo $$ >${path}.pid && exec 2>${path}.log && ${command(path)}
2. Load Monitor through ToolSearch. Arm it with \`timeout_ms\` 1800000 on \`until ! kill -0 "$(cat ${path}.pid)" 2>/dev/null; do sleep 5; done\`. Rearm on expiry until it reports the exit.
3. Return \`report\` as ${answer(path)}, or null when the run left no report.`,
            { label: `review:${by}`, phase: 'Review', model: 'haiku', effort: 'low', schema: hostedReport },
        );
        return result?.report;
    };
    const reviewers = {
        claude: (by) => agent(brief, { label: `review:${by}`, phase: 'Review', model: 'fable', effort: 'high', schema: reportSchema }),
        codex: hosted(
            (path) =>
                `sol=$(codex debug models | jq -er '[.models[] | select(.visibility == "list") | .slug | select(test("^gpt-[0-9]+([.][0-9]+)*-sol$"))] | max_by([scan("[0-9]+") | tonumber]) // error("No listed GPT Sol model")') && exec codex exec --ephemeral -s read-only -m "$sol" --output-schema /dev/fd/3 -o ${path}.json - >/dev/null <<<${prompt} 3<<<${format}`,
            (path) => `the JSON in ${path}.json`,
        ),
        antigravity: hosted(
            (path) => `cat >${path}.md <<<${prompt} && exec agy -p "$(cat ${path}.md)" --disable-slash-commands --model gemini-4-neon --effort xhigh --output-format json --print-timeout 60m --json-schema ${format} --settings '{"permissions":{"deny":["write_file(*)"]}}' >${path}.json`,
            (path) => `\`.structured_output\` of ${path}.json when its \`.status\` is \`SUCCESS\``,
        ),
    };
    const names = Object.keys(reviewers);
    const results = await pipeline(names, (by) => reviewers[by](by));
    return names.map((by, index) => {
        const report = results[index];
        const judgments = report?.files?.map(({ file, verdict }) => [file, verdict]);
        return { by, report, verdicts: new Map(judgments?.reverse()) };
    });
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [REBUILDS]

const reviews = await pipeline(
    files,
    (file) => rebuild(file, `Rebuild every site the focus reaches. ${hold} Return every instruction path you read or had loaded, including project and user instructions, memory, skills, references and docs.`, { label: `write:${file}`, phase: 'Write', schema: record({ loaded: list(text) }) }),
    (written, file) =>
        rebuild(
            file,
            `${diff(file)} The writer started from \`git show ${base}:${file}\` and read ${written?.loaded?.join(', ') ?? 'an unreported set of instruction files'}. Rebuild every miss and strengthen each weak choice. ${hold}
Give each miss’s final line, kind and what the writer left. Give its cause by relative path, line and exact quote, or a null line and the absent rule.`,
            { ...adversarial, label: `adversary:${file}`, schema: missSchema },
        ),
).then(review);
const missing = reviews.filter(({ report }) => !report).map(({ by }) => by);
log(`missing reviewers: ${missing.join(', ') || 'none'}`);

// --- [EDITS]

const submitted = (project) => reviews.values().flatMap(({ by, report }) => (project(report) ?? []).values().map((entry) => ({ ...entry, by })));
const proposals = Map.groupBy(
    submitted((report) => report?.edits),
    ({ path }) => path,
);
const edits = Map.groupBy(proposals, ([path]) => owner(path));
const defects = Map.groupBy(
    submitted((report) => report?.code),
    ({ file }) => file,
);
const merge = (paths = []) =>
    paths.flatMap(([path, changes]) => {
        const versions = Map.groupBy(changes, ({ old }) => old);
        return Array.from(versions, ([old, entries]) => ({ path, old, reviewers: new Set(entries.map(({ by }) => by)).size, proposals: entries.map((entry) => ({ by: entry.by, new: entry.new, evidence: entry.evidence })) }));
    });
const update =
    ([, owned]) =>
    () =>
        agent(
            `${read} Apply the edits below with writing:prose. Read each target section and use Edit to rebuild it in place. Merge proposals into the strongest wording, remove redundant wording and keep each fact at its source. Edit only the named guidance while fixers handle ${files.join(', ')}.
${guidanceForm}
${commit('your hunks in tracked files')}
Edits:
${JSON.stringify(merge(owned))}`,
            { label: 'edit:guidance', phase: 'Guidance', model: 'fable', effort: 'xhigh' },
        );
await parallel([
    ...Array.from(
        edits.entries().filter(([scope]) => scope),
        update,
    ),
    () =>
        pipeline(
            [...defects],
            ([file, issues]) =>
                rebuild(
                    file,
                    `${diff(file)} Rebuild each remaining defect below. ${commit(`the round’s hunks in ${file}, including the changes since ${base} and your fixes`)}
Defects:
${JSON.stringify(issues)}`,
                    { label: `fix:${file}`, phase: 'Fix' },
                ),
            (_, [file]) => rebuild(file, `${diff(file)} A fixer addressed reviewer findings. Rebuild every miss and strengthen each weak choice. ${hold}`, { ...adversarial, label: `adversary:fix:${file}` }),
        ),
]);

// --- [RESULT]

return { verdicts: files.map((file) => ({ file, ...Object.fromEntries(reviews.map(({ by, verdicts }) => [by, verdicts.get(file) ?? null])) })), outside: merge(edits.get(undefined)), missing, paths: { code: files, guidance: (edits.get(guidance) ?? []).map(([path]) => path) } };
