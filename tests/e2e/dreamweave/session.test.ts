import { join } from 'node:path';
import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { HeadlessSession } from '@rasm/testing-claude-mods/headless-session';
import { serveModel } from '@rasm/testing-claude-mods/serve-model';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Array, Cause, Deferred, Effect, FileSystem, Queue, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PLUGIN = join(import.meta.dirname, '../../../.artifacts/vite/@rasm/dreamweave');

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Json));
const memory = (stem: string, description: string, body = 'Body.') => `---\nname: ${stem}\ndescription: ${description}\nmetadata:\n    type: feedback\n---\n\n${body}\n`;
const lines = (text: string) => text.split('\n').filter((line) => line !== '');
const findStore = Effect.fnUntraced(function* (fs: FileSystem.FileSystem, folder: string) {
    const stores = join(folder, '../../../plugins/store');
    const names = yield* fs.readDirectory(stores);
    const file = yield* Effect.fromOption(
        Array.findFirst(names, (name) => name.startsWith('dreamweave_') && name.endsWith('.json')),
        () => new Cause.NoSuchElementError(`Dreamweave wrote no store in ${stores}`),
    );
    return join(stores, file);
});

const open = Effect.fnUntraced(function* ({
    memories,
    options = {},
    plugins = [],
    answer = () => Effect.succeed({ text: ['noted'] }),
}: {
    readonly memories: Record.ReadonlyRecord<string, string>;
    readonly options?: Record.ReadonlyRecord<string, Schema.Json>;
    readonly plugins?: readonly string[];
    readonly answer?: (unanswered: string, memoryFolder: string, runs: Effect.Effect<number>) => ReturnType<Parameters<typeof serveModel>[0]>;
}) {
    const fs = yield* FileSystem.FileSystem;
    const home = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
    const folder = join(home, 'config', 'projects', home.replaceAll(/[^0-9A-Za-z]/gv, '-'), 'memory');
    yield* fs.makeDirectory(join(home, 'bin'));
    yield* fs.makeDirectory(folder, { recursive: true });
    yield* Effect.forEach(Record.toEntries(memories), ([name, content]) => fs.writeFileString(join(folder, name), content));
    const partial = join(home, 'partial');
    yield* fs.writeFileString(join(home, 'bin', 'uv'), `#!/bin/sh\necho run >>"$HOME/runs"\ntest ! -f "$HOME/partial" || { cat "$HOME/partial"; rm "$HOME/partial"; kill -TERM $$; }\nPATH="\${PATH#*"$HOME/bin:"}" HOME='${process.env['HOME'] ?? ''}' exec uv "$@"\n`, { mode: 0o755 });
    const runs = Effect.map(
        Effect.orElseSucceed(fs.readFileString(join(home, 'runs')), () => ''),
        (text) => lines(text).length,
    );
    const { url, requests } = yield* serveModel(({ unanswered }) => answer(unanswered, folder, runs));
    const session = yield* HeadlessSession.make({ plugins: [PLUGIN, ...plugins], home, env: { ANTHROPIC_BASE_URL: url, PATH: `${join(home, 'bin')}:${process.env['PATH'] ?? ''}` }, flags: ['--settings', encodeJson({ pluginConfigs: { dreamweave: { options } } })] });
    return { ...session, folder, partial, index: Effect.map(fs.readFileString(join(folder, 'MEMORY.md')), lines), unanswered: Effect.map(Queue.clear(requests), Array.map(Struct.get('unanswered'))) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('memories of a session', (suite) => {
    suite.effect(
        'are indexed only after a change, including behind a link, and retried after an interrupted index',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const shared = join(yield* fs.makeTempDirectoryScoped(), 'beta.md');
            const counts = yield* Queue.unbounded<string>();
            yield* fs.writeFileString(shared, memory('beta', 'Beta before'));
            const session = yield* open({
                memories: { 'alpha.md': memory('alpha', 'Alpha trap') },
                answer: Effect.fnUntraced(function* (unanswered, _folder, runs) {
                    const { turn = '' } = /^turn (?<turn>\w+)$/mv.exec(unanswered)?.groups ?? {};
                    yield* Queue.offer(counts, `${turn} ${yield* runs}`);
                    yield* turn === 'changing' || turn === 'interrupted' ? Effect.orDie(fs.writeFileString(shared, memory('beta', `Beta ${turn}`))) : Effect.void;
                    return { text: ['noted'] };
                }),
            });
            yield* fs.symlink(shared, join(session.folder, 'beta.md'));
            yield* Effect.forEach(['opening', 'idle', 'changing', 'changed', 'unchanged'], (turn) => session.prompt(`turn ${turn}`), { discard: true });

            assert.deepStrictEqual(yield* Queue.clear(counts), ['opening 1', 'idle 1', 'changing 1', 'changed 2', 'unchanged 2']);
            assert.deepStrictEqual(yield* session.index, ['- [alpha](alpha.md) — Alpha trap', '- [beta](beta.md) — Beta changing']);

            yield* fs.writeFileString(session.partial, `${encodeJson({ _tag: 'Head', commit: 'partial' })}\n`);
            yield* session.prompt('turn interrupted');
            yield* session.prompt('turn retry');

            assert.strictEqual(yield* fs.exists(session.partial), false);
            assert.deepStrictEqual(yield* session.index, ['- [alpha](alpha.md) — Alpha trap', '- [beta](beta.md) — Beta interrupted']);
        }),
        { timeout: 90_000 },
    );

    suite.effect(
        'are written from what a turn taught, and committed under the name of their writer',
        Effect.fnUntraced(function* () {
            const fact = { kind: 'trap', claim: 'sed -i needs a suffix on macOS', evidence: 'exit 1', expiry: 'GNU sed there' };
            const session = yield* open({
                memories: {},
                options: { capture_headless: true },
                answer: (unanswered, folder) => {
                    const isJudge = unanswered.includes('Read ONLY the latest turn');
                    const isWriter = unanswered.includes('Verified facts to capture:');
                    const wrote = { toolUses: [{ name: 'Write', input: { file_path: join(folder, 'sed-suffix.md'), content: memory('sed-suffix', fact.claim) } }] };
                    return Effect.succeed(isWriter ? wrote : { text: [isJudge ? encodeJson({ facts: [fact], candidateStems: [] }) : 'done'] });
                },
            });
            yield* session.prompt('replace the word');
            yield* session.end;
            yield* session.exitStatus;
            const { stdout } = yield* runProcess(['git', '-C', session.folder, 'log', '--format=%(trailers:key=Source,valueonly,separator=%x2C)']);

            assert.deepStrictEqual(yield* session.index, [`- [sed-suffix](sed-suffix.md) — ${fact.claim}`]);
            assert.deepStrictEqual(lines(stdout), ['capture']);
        }),
        { timeout: 90_000 },
    );

    suite.effect(
        'are named again after a compaction and after `/clear`, once each',
        Effect.fnUntraced(function* () {
            const session = yield* open({ memories: { 'alpha.md': memory('alpha', 'Quasar telescope alignment drifts'), 'beta.md': memory('beta', 'Umbrella stand wobbles') } });
            const isCued = Effect.andThen(
                session.prompt('why does the quasar telescope alignment drift'),
                Effect.map(session.unanswered, (messages) => (messages.at(-1)?.split('share rare words with this prompt').length ?? 0) - 1),
            );
            const before = yield* Effect.all([isCued, isCued]);
            yield* session.prompt('/compact');
            const compacted = yield* isCued;
            yield* session.prompt('/clear');

            assert.deepStrictEqual([before, compacted, yield* isCued], [[1, 0], 1, 1]);
        }),
        { timeout: 90_000 },
    );

    suite.effect(
        'stand beside each skill of the session after every compaction, whole or named for a reload',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const skills = Array.makeBy(7, (index) => `manual-${index}`);
            const last = (skill: string) => `Last rule of ${skill}.`;
            const plugin = yield* temporaryFolder({
                '.claude-plugin/plugin.json': '{ "name": "shop", "description": "Holds long skills" }',
                ...Record.fromIterableWith(skills, (skill) => [`skills/${skill}/SKILL.md`, `---\nname: ${skill}\ndescription: Rules of ${skill}\n---\n\n${`A rule of ${skill}.\n`.repeat(2000)}${last(skill)}\n`]),
            });
            const session = yield* open({ memories: {}, plugins: [plugin], answer: (unanswered) => Effect.succeed(unanswered.includes('read the manuals') ? { toolUses: skills.map((skill) => ({ name: 'Skill', input: { skill: `shop:${skill}` } })) } : { text: ['noted'] }) });
            const compacted = Effect.gen(function* () {
                yield* session.prompt('/compact');
                yield* session.unanswered;
                yield* session.prompt('go on');
                const [message = ''] = yield* session.unanswered;
                const skillsIn = (sentence: RegExp) => skills.filter((skill) => sentence.exec(message)?.[0].includes(`shop:${skill}`));
                const whole = skillsIn(/need no reload: .*/v);
                return { whole: skills.filter((skill) => message.split(last(skill)).length === 2), toReload: skillsIn(/cut short or left out to save room: .*?\. /v).filter((skill) => !whole.includes(skill)) };
            });
            yield* session.prompt('read the manuals');
            const complete = yield* compacted;
            const store = yield* findStore(fs, session.folder);
            yield* fs.writeFileString(store, (yield* fs.readFileString(store)).replaceAll(/"shop:manual-(?=[06]")/gv, '"gone:manual-'));

            assert.deepStrictEqual(
                [complete, yield* compacted],
                [
                    { whole: skills.slice(2), toReload: ['manual-0', 'manual-1'] },
                    { whole: skills.slice(2, -1), toReload: ['manual-0', 'manual-1', 'manual-6'] },
                ],
            );
        }),
        { timeout: 90_000 },
    );

    suite.effect(
        'are consolidated again two minutes after a consolidation that never ended',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const whileRunning = yield* Deferred.make<string>();
            const session = yield* open({
                memories: { 'alpha.md': memory('alpha', 'Alpha trap') },
                answer: (unanswered, folder) =>
                    unanswered.includes('Consolidate in place')
                        ? findStore(fs, folder).pipe(
                              Effect.flatMap(fs.readFileString),
                              Effect.orDie,
                              Effect.tap((text) => Deferred.succeed(whileRunning, text)),
                              Effect.as({ text: ['all clean'] }),
                          )
                        : Effect.succeed({ text: ['noted'] }),
            });
            const answer = 'dreamweave: dream: all clean';

            assert.strictEqual(yield* session.prompt('/dream'), answer);

            const values = yield* Deferred.await(whileRunning);
            yield* fs.writeFileString(
                yield* findStore(fs, session.folder),
                values.replace(/(?<="expiresAtMs": ?)\d+/v, (expiry) => `${Number(expiry) - 120_000}`),
            );

            assert.strictEqual(yield* session.prompt('/dream'), answer);
        }),
        { timeout: 60_000 },
    );
});
