import { join } from 'node:path';
import process from 'node:process';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { expect, layer } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { HeadlessSession } from '@rasm/testing-claude-mods/headless-session';
import { serveModel } from '@rasm/testing-claude-mods/serve-model';
import { Array, Deferred, Effect, FileSystem, Function, Queue, Record, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PLUGIN = join(import.meta.dirname, '../../../.artifacts/vite/@rasm/dreamweave');

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Json));
const memory = (stem: string, description: string, body = 'Body.') => `---\nname: ${stem}\ndescription: ${description}\nmetadata:\n    type: feedback\n---\n\n${body}\n`;
const lines = (text: string) => text.split('\n').filter((line) => line !== '');
const findStore = (fs: FileSystem.FileSystem, folder: string) => {
    const stores = join(folder, '../../../plugins/store');
    return Effect.map(fs.readDirectory(stores), (names) => join(stores, names.find((name) => name.startsWith('dreamweave')) ?? ''));
};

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
    const { stdout } = yield* runProcess(['sh', '-c', 'command -v uv']);
    yield* fs.makeDirectory(join(home, 'bin'));
    yield* fs.makeDirectory(folder, { recursive: true });
    yield* Effect.forEach(Record.toEntries(memories), ([name, content]) => fs.writeFileString(join(folder, name), content));
    yield* fs.writeFileString(join(home, 'bin', 'uv'), `#!/bin/sh\necho run >>'${home}/runs'\nHOME='${process.env['HOME'] ?? ''}' exec ${stdout.trim()} "$@"\n`);
    yield* runProcess(['chmod', '+x', join(home, 'bin', 'uv')]);
    const runs = Effect.map(
        Effect.orElseSucceed(fs.readFileString(join(home, 'runs')), () => ''),
        (text) => lines(text).length,
    );
    const { url, requests } = yield* serveModel(({ unanswered }) => answer(unanswered, folder, runs));
    const session = yield* HeadlessSession.make({ plugins: [PLUGIN, ...plugins], home, env: { ANTHROPIC_BASE_URL: url, PATH: `${join(home, 'bin')}:${process.env['PATH'] ?? ''}` }, flags: ['--settings', encodeJson({ pluginConfigs: { dreamweave: { options } } })] });
    return { ...session, folder, index: Effect.map(fs.readFileString(join(folder, 'MEMORY.md')), lines), asked: Effect.map(Queue.clear(requests), (held) => held.map(({ unanswered }) => unanswered)) };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(nodeServices, { excludeTestServices: true })('memories of a session', (it) => {
    it.effect(
        'are indexed at the end of the turn a file changed in, behind a link too, and never without a change',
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
                    yield* turn === 'changing' ? Effect.orDie(fs.writeFileString(shared, memory('beta', 'Beta after'))) : Effect.void;
                    return { text: ['noted'] };
                }),
            });
            yield* fs.symlink(shared, join(session.folder, 'beta.md'));
            yield* Effect.forEach(['opening', 'idle', 'changing', 'changed', 'unchanged'], (turn) => session.prompt(`turn ${turn}`), { discard: true });

            expect(yield* Queue.clear(counts)).toStrictEqual(['opening 1', 'idle 1', 'changing 1', 'changed 2', 'unchanged 2']);
            expect(yield* session.index).toStrictEqual(['- [alpha](alpha.md) — Alpha trap', '- [beta](beta.md) — Beta after']);
        }),
        { timeout: 90_000 },
    );

    it.effect(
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
            const { stdout } = yield* runProcess(['git', '-C', session.folder, 'log', '--format=%(trailers:key=Source,valueonly,separator=%x2C)'], { accepts: Function.constTrue });

            expect(yield* session.index).toStrictEqual([`- [sed-suffix](sed-suffix.md) — ${fact.claim}`]);
            expect(lines(stdout)).toStrictEqual(['capture']);
        }),
        { timeout: 90_000 },
    );

    it.effect(
        'are named again after a compaction and after `/clear`, once each',
        Effect.fnUntraced(function* () {
            const session = yield* open({ memories: { 'alpha.md': memory('alpha', 'Quasar telescope alignment drifts'), 'beta.md': memory('beta', 'Umbrella stand wobbles') } });
            const isCued = Effect.andThen(
                session.prompt('why does the quasar telescope alignment drift'),
                Effect.map(session.asked, (asked) => (asked.at(-1)?.split('share rare words with this prompt').length ?? 0) - 1),
            );
            const before = yield* Effect.all([isCued, isCued]);
            yield* session.prompt('/compact');
            const compacted = yield* isCued;
            yield* session.prompt('/clear');

            expect([before, compacted, yield* isCued]).toStrictEqual([[1, 0], 1, 1]);
        }),
        { timeout: 90_000 },
    );

    it.effect(
        'stand beside each skill of the session after every compaction, whole or named for a reload',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const plugin = yield* fs.makeTempDirectoryScoped();
            const skills = Array.makeBy(7, (at) => `manual-${at}`);
            const last = (skill: string) => `Last rule of ${skill}.`;
            yield* fs.makeDirectory(join(plugin, '.claude-plugin'));
            yield* fs.writeFileString(join(plugin, '.claude-plugin', 'plugin.json'), '{ "name": "shop", "description": "Holds long skills" }');
            yield* Effect.forEach(skills, (skill) =>
                Effect.andThen(fs.makeDirectory(join(plugin, 'skills', skill), { recursive: true }), fs.writeFileString(join(plugin, 'skills', skill, 'SKILL.md'), `---\nname: ${skill}\ndescription: Rules of ${skill}\n---\n\n${`A rule of ${skill}.\n`.repeat(2000)}${last(skill)}\n`)),
            );
            const session = yield* open({ memories: {}, plugins: [plugin], answer: (unanswered) => Effect.succeed(unanswered.includes('read the manuals') ? { toolUses: skills.map((skill) => ({ name: 'Skill', input: { skill: `shop:${skill}` } })) } : { text: ['noted'] }) });
            const compacted = Effect.gen(function* () {
                yield* session.prompt('/compact');
                yield* session.asked;
                yield* session.prompt('go on');
                const [asked = ''] = yield* session.asked;
                const named = (sentence: RegExp) => skills.filter((skill) => sentence.exec(asked)?.[0].includes(`shop:${skill}`));
                const standing = named(/need no reload: .*/v);
                return { whole: skills.filter((skill) => asked.split(last(skill)).length === 2), toReload: named(/cut short or left out to save room: .*?\. /v).filter((skill) => !standing.includes(skill)) };
            });
            yield* session.prompt('read the manuals');
            const stored = yield* compacted;
            const store = yield* findStore(fs, session.folder);
            yield* fs.writeFileString(store, (yield* fs.readFileString(store)).replaceAll(/"shop:manual-(?=[06]")/gv, '"gone:manual-'));

            expect([stored, yield* compacted]).toStrictEqual([
                { whole: skills.slice(2), toReload: ['manual-0', 'manual-1'] },
                { whole: skills.slice(2, -1), toReload: ['manual-0', 'manual-1', 'manual-6'] },
            ]);
        }),
        { timeout: 90_000 },
    );

    it.effect(
        'are consolidated again two minutes after a consolidation that never ended',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const stored = yield* Deferred.make<string>();
            const session = yield* open({
                memories: { 'alpha.md': memory('alpha', 'Alpha trap') },
                answer: (unanswered, folder) =>
                    unanswered.includes('Consolidate in place')
                        ? findStore(fs, folder).pipe(
                              Effect.flatMap(fs.readFileString),
                              Effect.orDie,
                              Effect.tap((text) => Deferred.succeed(stored, text)),
                              Effect.as({ text: ['all clean'] }),
                          )
                        : Effect.succeed({ text: ['noted'] }),
            });
            const first = yield* session.prompt('/dream');
            const held = yield* Deferred.await(stored);
            yield* fs.writeFileString(
                yield* findStore(fs, session.folder),
                held.replace(/(?<="expiresAtMs": ?)\d+/v, (at) => `${Number(at) - 120_000}`),
            );

            expect(held).toContain('"expiresAtMs"');
            expect([first, yield* session.prompt('/dream')]).toStrictEqual(['dreamweave: dream: all clean', 'dreamweave: dream: all clean']);
        }),
        { timeout: 60_000 },
    );
});
