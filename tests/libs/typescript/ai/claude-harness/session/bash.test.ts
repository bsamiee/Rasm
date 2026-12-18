import { assert, describe, expect, it } from '@effect/vitest';
import { makePlatform } from '@rasm/claude-harness/host/platform';
import { Bash } from '@rasm/claude-harness/session/bash';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import type { Child, ChildOpenArgs, EngineInterface, FsBytes, StoreCondition, StoreSetResult } from 'claude-code';
import { Chunk, ConfigProvider, Effect, MutableRef, Number, Option, Schema } from 'effect';
import { processor } from 'sh-syntax/sync';
import { HarnessFixture } from '#/fake-engine';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHILD = Schema.decodeUnknownSync(Schema.declare((token): token is Child => typeof token === 'string' && token.startsWith('fixture-')))('fixture-child');

// --- [OPERATIONS] ----------------------------------------------------------------------

const fileWriter = (record: (path: string, data: string | FsBytes, options?: StoreCondition) => void, outcome: StoreSetResult): EngineInterface['fs']['write'] => {
    function write(path: string, data: string | FsBytes): Promise<void>;
    function write(path: string, data: string | FsBytes, options: StoreCondition): Promise<StoreSetResult>;
    function write(path: string, data: string | FsBytes, options?: StoreCondition): Promise<void | StoreSetResult> {
        record(path, data, options);
        return Promise.resolve(options === undefined ? undefined : outcome);
    }
    return write;
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('Bash session', () => {
    it.effect.each(['echo blue; echo green', 'echo blue | cat', 'COLOR=blue echo green', 'echo blue &'])('rejects a non-simple command without opening a child: %s', (source) =>
        Effect.gen(function* () {
            const opened = MutableRef.make(Chunk.empty<ChildOpenArgs>());
            const reads = MutableRef.make(0);
            const host = HarnessFixture.host({
                process: {
                    open: (args) => {
                        MutableRef.update(opened, Chunk.append(args));
                        return Promise.resolve({ token: CHILD, pid: 7 });
                    },
                    read: () => Promise.resolve(MutableRef.updateAndGet(reads, Number.increment) === 1 ? { stream: 'stdout', text: 'HOME=/fixture\0SHELL=/bin/sh\0' } : { exit: { code: 0, signal: null } }),
                    close: () => Promise.resolve(),
                },
                session: { id: () => Promise.resolve('sample-session'), cwd: () => Promise.resolve('/fixture') },
                fs: { stat: () => Promise.reject(new Error('stat failed: ENOENT')) },
            });
            const run = Effect.gen(function* () {
                const shell = yield* Shell.make({ processor });
                const { service } = yield* HarnessFixture.engine(host);
                const bash = yield* Bash.make(shell).pipe(Effect.provideService(Engine, service), Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnvRecord({ CLAUDE_PLUGIN_DATA: '/fixture/data', CLAUDE_PID: '12' })));
                const script = yield* shell.read(source, { dialect: Dialect.posix('/bin/sh', {}), cwd: '/fixture' });
                const context = yield* bash.shell(Option.none());

                expect(yield* Effect.flip(context.exec(script))).toMatchObject({ reason: { _tag: 'BadArgument' } });
            });
            yield* run.pipe(Effect.provide(makePlatform(host)));

            expect(Chunk.toReadonlyArray(opened.current).map(({ argv }) => argv)).toStrictEqual([['env', '-0']]);
        }),
    );

    it.effect('sources only the newest shell snapshot before the launched file and numbered hooks', () =>
        Effect.gen(function* () {
            const writes = MutableRef.make(Chunk.empty<{ readonly path: string; readonly text: string }>());
            const dialectSources = MutableRef.make(Chunk.empty<string | undefined>());
            const reads = MutableRef.make(0);
            const home = '/fixture/.claude';
            const files = new Map<string, number>([
                [`${home}/shell-snapshots/snapshot-sh-first`, 20],
                [`${home}/shell-snapshots/snapshot-sh-last`, 80],
                ['/fixture/launch.sh', 1],
                [`${home}/session-env/sample-session/3-hook-10.sh`, 40],
                [`${home}/session-env/sample-session/3-hook-2.sh`, 60],
            ]);
            const host = HarnessFixture.host({
                process: {
                    open: () => Promise.resolve({ token: CHILD, pid: 7 }),
                    read: () => Promise.resolve(MutableRef.updateAndGet(reads, Number.increment) === 1 ? { stream: 'stdout', text: 'HOME=/fixture\0SHELL=/bin/sh\0CLAUDE_ENV_FILE=/fixture/launch.sh\0' } : { exit: { code: 0, signal: null } }),
                    close: () => Promise.resolve(),
                },
                session: { id: () => Promise.resolve('sample-session'), cwd: () => Promise.resolve('/fixture') },
                fs: {
                    stat: (file) => {
                        const mtime = files.get(file);
                        return mtime === undefined ? Promise.reject(new Error('stat failed: ENOENT')) : Promise.resolve({ kind: 'file', isLink: false, size: 1, mtimeMs: mtime });
                    },
                    list: (folder = '') => Promise.resolve([...files.entries()].flatMap(([file, mtimeMs]) => (file.slice(0, file.lastIndexOf('/')) === folder ? [{ name: file.slice(file.lastIndexOf('/') + 1), kind: 'file' as const, isLink: false, size: 1, mtimeMs }] : []))),
                    write: fileWriter(
                        (file, data) => {
                            assert(typeof data === 'string');
                            MutableRef.update(writes, Chunk.append({ path: file, text: data }));
                        },
                        { isSet: true, version: 1 },
                    ),
                },
            });
            yield* Effect.gen(function* () {
                const shell = yield* Shell.make({ processor });
                const { service } = yield* HarnessFixture.engine(host);
                const bash = yield* Bash.make({
                    read: shell.read,
                    dialect: ({ source }) =>
                        Effect.sync(() => {
                            MutableRef.update(dialectSources, Chunk.append(source));
                            return Dialect.posix('/bin/sh', {});
                        }),
                }).pipe(Effect.provideService(Engine, service), Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnvRecord({ CLAUDE_PLUGIN_DATA: '/fixture/data', CLAUDE_PID: '12' })));
                const context = yield* bash.shell(Option.none());

                expect((yield* context.environment).cwd).toBe('/fixture');

                yield* context.environment;

                expect(Chunk.toReadonlyArray(writes.current)).toHaveLength(1);
                expect(Chunk.toReadonlyArray(writes.current)[0]?.text).toBe(['. /fixture/.claude/shell-snapshots/snapshot-sh-last', '. /fixture/launch.sh', '. /fixture/.claude/session-env/sample-session/3-hook-2.sh', '. /fixture/.claude/session-env/sample-session/3-hook-10.sh'].join('\n'));
                expect(Chunk.toReadonlyArray(dialectSources.current)).toStrictEqual([Chunk.toReadonlyArray(writes.current)[0]?.path]);
            }).pipe(Effect.provide(makePlatform(host)));
        }),
    );
});
