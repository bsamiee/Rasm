import { join } from 'node:path';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, layer } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { Arbitrary, Effect, Equal, FileSystem, Function, HashMap, Option, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPT = join(import.meta.dirname, '../../../plugins/claude/dreamweave/skills/memory/scripts/index.py');
const STEMS = ['alpha', 'beta', 'gamma'];
const FORMS = { prose: (to: string) => `See [[${to}]].`, span: (to: string) => `Write \`[[${to}]]\`.`, fence: (to: string) => `\`\`\`md\n[[${to}]]\n\`\`\`` };

// --- [TYPES] ---------------------------------------------------------------------------

const Stem = Schema.Literals(STEMS);
const Source = Schema.Literals(['manual', 'dream']);
const Memory = Schema.Struct({ words: Schema.Natural, links: Schema.Array(Schema.Struct({ to: Stem, form: Schema.Literals(Struct.keys(FORMS)) })).check(Schema.isMaxLength(2)) });
const Step = Schema.TaggedUnion({ Write: { stem: Stem, memory: Memory, source: Source }, Remove: { stem: Stem, source: Source }, Undo: {} });

type Files = HashMap.HashMap<string, typeof Memory.Type>;
type Commit = { readonly files: Files; readonly index: string; readonly isDream: boolean };
type Folder = { readonly files: Files; readonly commits: readonly Commit[]; readonly isOpened: boolean };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRows = Schema.decodeUnknownSync(Schema.Array(Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ _tag: Schema.String }), [Schema.Record(Schema.String, Schema.Json)]))));
const print = (stem: string, { words, links }: typeof Memory.Type) => ['---', `name: ${stem}`, `description: Trap ${words}`, 'metadata:', '    type: feedback', '---', ...links.map(({ to, form }) => `\n${FORMS[form](to)}`), ''].join('\n');
const targets = ({ links }: typeof Memory.Type) => links.flatMap(({ to, form }) => (form === 'prose' ? [to] : []));
const last = (commits: readonly Commit[]) => commits.at(-1)?.files ?? HashMap.empty<string, typeof Memory.Type>();
const differing = (left: Files, right: Files) => STEMS.filter((stem) => !Equal.equals(HashMap.get(left, stem), HashMap.get(right, stem)));
const list = (files: Files) =>
    STEMS.flatMap((stem) =>
        files.pipe(
            HashMap.get(stem),
            Option.map(({ words }) => `- [${stem}](${stem}.md) — Trap ${words}\n`),
            Option.toArray,
        ),
    ).join('');
const restore = (into: Files, from: Files, stems: readonly string[]) => stems.reduce((files, stem) => HashMap.modifyAt(files, stem, () => HashMap.get(from, stem)), into);

const save = ({ commits, isOpened }: Folder, files: Files, isDream: boolean): Folder => {
    const isBroken = (memory: typeof Memory.Type) => isOpened && targets(memory).some((to) => !HashMap.has(files, to));
    const blocked = differing(files, last(commits)).filter((stem) => Option.exists(HashMap.get(files, stem), isBroken));
    const commit = { files: restore(files, last(commits), blocked), index: list(files), isDream };
    const isSame = differing(commit.files, last(commits)).length === 0 && commit.index === (commits.at(-1)?.index ?? '');
    return { files, isOpened: true, commits: isSame ? commits : [...commits, commit] };
};

const remove = (folder: Folder, stem: string, isDream: boolean): readonly [string, Folder] => {
    const linkers = STEMS.filter((name) => name !== stem && Option.exists(HashMap.get(folder.files, name), (memory) => targets(memory).includes(stem)));
    const isHeld = HashMap.has(folder.files, stem);
    const refusal = isHeld ? `${stem} is still linked by ${linkers.join(', ')}; update or remove those links first` : `${stem}.md does not exist`;
    return isHeld && linkers.length === 0 ? ['', save(folder, HashMap.remove(folder.files, stem), isDream)] : [refusal, { ...folder, isOpened: true }];
};

const undo = (folder: Folder): readonly [string, Folder] => {
    const { files, commits, isOpened } = folder;
    const dreamIndex = commits.findLastIndex(({ isDream }) => isDream);
    const before = last(commits.slice(0, Math.max(dreamIndex, 0)));
    const after = last(commits.slice(0, dreamIndex + 1));
    const dreamStems = differing(before, after);
    const refusal = [
        isOpened ? '' : 'no git repository',
        commits.length === 0 ? 'repository has no commits' : '',
        differing(files, last(commits)).length === 0 ? '' : 'working tree has uncommitted changes',
        dreamIndex === -1 ? 'no un-reverted dream commit found' : '',
        dreamStems.some((stem) => differing(after, files).includes(stem)) ? 'drifted since' : '',
    ].find((reason) => reason !== '');
    const restored = restore(files, before, dreamStems);
    return refusal === undefined ? ['', { files: restored, isOpened, commits: [...commits.map((commit, position) => (position === dreamIndex ? { ...commit, isDream: false } : commit)), { files: restored, index: list(restored), isDream: false }] }] : [`undo: ${refusal}`, folder];
};

// --- [FIXTURES] ------------------------------------------------------------------------

const QUOTED = [
    Step.cases.Write.make({
        stem: 'alpha',
        memory: {
            words: 1,
            links: [
                { to: 'beta', form: 'span' },
                { to: 'gamma', form: 'fence' },
            ],
        },
        source: 'manual',
    }),
    Step.cases.Write.make({ stem: 'beta', memory: { words: 2, links: [{ to: 'alpha', form: 'span' }] }, source: 'dream' }),
    Step.cases.Write.make({ stem: 'gamma', memory: { words: 3, links: [{ to: 'alpha', form: 'fence' }] }, source: 'manual' }),
];

// --- [TESTS] ---------------------------------------------------------------------------

layer(nodeServices, { excludeTestServices: true })('a folder of memories', (it) => {
    it.effect.prop(
        'holds, indexes and commits what a plain record of memories holds, after any edits, removals and undone passes',
        { before: Arbitrary.array(Arbitrary.schema(Step), { maxLength: 4 }), after: Arbitrary.array(Arbitrary.schema(Step), { maxLength: 4 }) },
        Effect.fnUntraced(function* ({ before, after }) {
            const fs = yield* FileSystem.FileSystem;
            const root = yield* fs.makeTempDirectoryScoped();
            const index = (...args: readonly string[]) => runProcess(['uv', 'run', '--no-config', '--locked', '--script', SCRIPT, ...args], { accepts: Function.constTrue }).pipe(Effect.map(({ stdout }) => decodeRows(stdout.split('\n').filter((line) => line !== ''))));
            const start: Folder = { files: HashMap.empty(), commits: [], isOpened: false };
            yield* Effect.reduce(
                [...before, ...QUOTED, ...after, ...STEMS.map((stem) => Step.cases.Remove.make({ stem, source: 'manual' }))],
                () => start,
                Effect.fnUntraced(function* (folder: Folder, step) {
                    const [refusal, next] = Step.match(step, { Write: ({ stem, memory, source }) => ['', save(folder, HashMap.set(folder.files, stem, memory), source === 'dream')] as const, Remove: ({ stem, source }) => remove(folder, stem, source === 'dream'), Undo: () => undo(folder) });
                    const rows = yield* Step.match(step, {
                        Write: ({ stem, memory, source }) => Effect.andThen(fs.writeFileString(join(root, `${stem}.md`), print(stem, memory)), index('--source', source, '--', root)),
                        Remove: ({ stem, source }) => index('--remove', '--source', source, '--', root, stem),
                        Undo: () => index('--undo', root),
                    });
                    const messages = rows.flatMap(({ _tag, message }) => (_tag === 'Refusal' && typeof message === 'string' ? [message] : []));
                    const memoryIndex = yield* fs.readFileString(join(root, 'MEMORY.md')).pipe(Effect.orElseSucceed(() => ''));
                    const { stdout } = yield* runProcess(['sh', '-c', String.raw`for stem; do git show "HEAD:$stem.md" 2>/dev/null; printf '\0'; done`, 'sh', ...STEMS], { cwd: root });

                    assert.deepStrictEqual(
                        messages.map((message) => message.slice(0, refusal.length)),
                        refusal === '' ? [] : [refusal],
                    );
                    assert.strictEqual(memoryIndex, list(next.files));
                    assert.deepStrictEqual(
                        stdout.split('\0').slice(0, -1),
                        STEMS.map((stem) => Option.match(HashMap.get(last(next.commits), stem), { onNone: () => '', onSome: (memory) => print(stem, memory) })),
                    );

                    return next;
                }),
            );
        }),
        { arbitrary: { runs: 8, concurrency: 8 }, timeout: 180_000 },
    );
});
