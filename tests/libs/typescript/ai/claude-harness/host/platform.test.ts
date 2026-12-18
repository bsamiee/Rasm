import { Buffer } from 'node:buffer';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, expect, it } from '@effect/vitest';
import { makePlatform } from '@rasm/claude-harness/host/platform';
import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { Bash } from '@rasm/claude-harness/session/bash';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Ledger } from '@rasm/claude-harness/session/ledger';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import type { Child, ChildOpenArgs, EngineInterface, FsBytes, FsReadBytesOptions, FsReadOptions, FsReadTextOptions, StoreCondition, StoreDeleteResult, StoreSetResult, HookStream, HttpResponse, HttpStreamChunk, ToolCallInput, ToolCallResult } from 'claude-code';
import { Cause, Clock, ConfigProvider, Chunk, Effect, Fiber, FileSystem, HashMap, MutableRef, Number, Option, Path, Scheduler, Schema, Stream, SubscriptionRef } from 'effect';
import { HttpClient } from 'effect/http';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';
import { build, type Plugin } from 'vite';
import { HarnessFixture } from '#/fake-engine';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMIT = 4 * 1024 * 1024;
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

const bundleParser = Effect.fnUntraced(function* (size: number) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const root = yield* fs.makeTempDirectoryScoped();
    const parser = path.join(root, 'parser.wasm');
    const entry = path.join(root, 'entry.js');
    yield* fs.writeFile(parser, new Uint8Array());
    yield* fs.truncate(parser, size);
    yield* fs.writeFileString(entry, "import { shade } from 'sample-parser'; console.log(shade);");
    const plugin = claudeCodePlugin().plugins?.find((candidate): candidate is Plugin => typeof candidate === 'object' && candidate !== null && 'name' in candidate && candidate.name === '@rasm/claude-harness/plugin/vite.node');
    assert(plugin?.generateBundle);
    const marker: Plugin = {
        name: 'fixture-parser',
        resolveId(id) {
            return id === 'sample-parser' ? { id: '\0sample-parser', meta: { [plugin.name]: parser } } : null;
        },
        load(id) {
            return id === '\0sample-parser' ? 'console.log("fixture"); export const shade = "blue";' : null;
        },
    };
    return yield* Effect.tryPromise({
        try: () => build({ root, configFile: false, logLevel: 'silent', plugins: [marker, { name: 'fixture-generation', generateBundle: plugin.generateBundle }], build: { write: false, rolldownOptions: { input: entry, treeshake: false }, reportCompressedSize: false } }),
        catch: (cause) => new Cause.UnknownError(cause, Error.isError(cause) ? cause.message : 'Unexpected non-Error build refusal'),
    });
});

const progress = (advance: bigint) => {
    const time = MutableRef.make(0n);
    const step = () => MutableRef.updateAndGet(time, (held) => held + advance);
    const clock: Clock.Clock = { currentTimeMillisUnsafe: () => 0, currentTimeMillis: Effect.succeed(0), currentTimeNanosUnsafe: () => 0n, currentTimeNanos: Effect.succeed(0n), monotonicTimeNanosUnsafe: step, monotonicTimeNanos: Effect.sync(step), sleep: () => Effect.void };
    return Effect.gen(function* () {
        const count = MutableRef.make(0);
        const fiber = yield* Effect.forkChild(
            Effect.repeat(
                Effect.sync(() => MutableRef.update(count, Number.increment)),
                { times: 399 },
            ),
            { startImmediately: true },
        );
        const before = MutableRef.get(count);
        yield* Fiber.join(fiber);
        return { before, after: MutableRef.get(count) };
    }).pipe(Effect.provide(makePlatform(HarnessFixture.host())), Effect.provideService(Clock.Clock, clock), Effect.provideService(Scheduler.MaxOpsBeforeYield, 100_000));
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('Platform file adapter', () => {
    it.effect('reads across the transfer boundary and decodes a split UTF-8 codepoint only after joining', () =>
        Effect.gen(function* () {
            const expected = `${'a'.repeat(LIMIT - 1)}界!`;
            const bytes = new TextEncoder().encode(expected);
            const reads = MutableRef.make(Chunk.empty<FsReadOptions>());
            function read(path: string): Promise<string>;
            function read(path: string, options: FsReadBytesOptions): Promise<FsBytes>;
            function read(path: string, options: FsReadTextOptions): Promise<string>;
            function read(path: string, options: FsReadOptions): Promise<string | FsBytes>;
            function read(_path: string, options?: FsReadOptions): Promise<string | FsBytes> {
                const byteOptions = Option.liftPredicate(options, (value): value is FsReadBytesOptions => value?.as === 'bytes').pipe(Option.getOrThrowWith(() => new Error('non-chunked read')));
                MutableRef.update(reads, Chunk.append(byteOptions));
                const offset = byteOptions.offset ?? 0;
                return Promise.resolve({ base64: bytes.subarray(offset, offset + (byteOptions.length ?? bytes.length)).toBase64() });
            }
            const platform = makePlatform(HarnessFixture.host({ fs: { stat: () => Promise.resolve({ size: bytes.length, mtimeMs: 17, kind: 'file', isLink: false }), read } }));
            const fs = yield* FileSystem.FileSystem.pipe(Effect.provide(platform));

            expect(yield* fs.readFileString('/fixture/sample.txt')).toBe(expected);
            expect(Chunk.toReadonlyArray(reads.current)).toStrictEqual([
                { as: 'bytes', offset: 0, length: LIMIT },
                { as: 'bytes', offset: LIMIT, length: LIMIT },
            ]);
        }),
    );

    it.effect('submits a zero-version precondition for an exclusive write and maps its refusal to AlreadyExists', () =>
        Effect.gen(function* () {
            const attempts = MutableRef.make(Chunk.empty<unknown>());
            const fs = yield* FileSystem.FileSystem.pipe(
                Effect.provide(
                    makePlatform(
                        HarnessFixture.host({
                            fs: {
                                write: fileWriter(
                                    (path, content, options) => {
                                        MutableRef.update(attempts, Chunk.append({ path, content, options }));
                                    },
                                    { isSet: false, version: 12 },
                                ),
                            },
                        }),
                    ),
                ),
            );
            const failure = yield* Effect.flip(fs.writeFileString('/fixture/color.txt', 'blue', { flag: 'wx' }));

            expect(failure.reason._tag).toBe('AlreadyExists');
            expect(Chunk.toReadonlyArray(attempts.current)).toStrictEqual([{ path: '/fixture/color.txt', content: 'blue', options: { ifVersion: 0 } }]);
        }),
    );

    it.effect('removes a nested directory in postorder while treating a linked directory as a leaf', () =>
        Effect.gen(function* () {
            const listed = MutableRef.make(Chunk.empty<string>());
            const removed = MutableRef.make(Chunk.empty<string>());
            function remove(path: string): Promise<void>;
            function remove(path: string, options: StoreCondition): Promise<StoreDeleteResult>;
            function remove(path: string, options?: StoreCondition): Promise<void | StoreDeleteResult> {
                MutableRef.update(removed, Chunk.append(path));
                return Promise.resolve(options === undefined ? undefined : { isDeleted: true, version: 0 });
            }
            const fs = yield* FileSystem.FileSystem.pipe(
                Effect.provide(
                    makePlatform(
                        HarnessFixture.host({
                            fs: {
                                stat: () => Promise.resolve({ kind: 'dir', size: 0, mtimeMs: 1, isLink: false }),
                                list: (folder = '') => {
                                    MutableRef.update(listed, Chunk.append(folder));
                                    return Promise.resolve(
                                        folder === '/fixture/tree'
                                            ? [
                                                  { name: 'nested', kind: 'dir', isLink: false, size: 0, mtimeMs: 1 },
                                                  { name: 'link', kind: 'dir', isLink: true, size: 0, mtimeMs: 1 },
                                              ]
                                            : [{ name: 'leaf', kind: 'file', isLink: false, size: 5, mtimeMs: 1 }],
                                    );
                                },
                                remove,
                            },
                        }),
                    ),
                ),
            );
            yield* fs.remove('/fixture/tree', { recursive: true });

            expect(new Set(listed.current)).toStrictEqual(new Set(['/fixture/tree', '/fixture/tree/nested']));
            expect(Chunk.toReadonlyArray(removed.current).toSorted()).toStrictEqual(['/fixture/tree', '/fixture/tree/link', '/fixture/tree/nested', '/fixture/tree/nested/leaf']);
            expect(removed.current.pipe(Chunk.toReadonlyArray).indexOf('/fixture/tree/nested/leaf')).toBeLessThan(removed.current.pipe(Chunk.toReadonlyArray).indexOf('/fixture/tree/nested'));
            expect(Chunk.toReadonlyArray(removed.current).at(-1)).toBe('/fixture/tree');
        }),
    );
});

describe('Platform process adapter', () => {
    it.effect.each([
        { extendEnv: false, expected: { argv: ['env', '-i', '--', 'COLOR=blue', 'paint', 'swatch'] } },
        { extendEnv: true, expected: { argv: ['env', '-u', 'OLD', '--', 'paint', 'swatch'], env: { COLOR: 'blue' } } },
    ])('preserves environment semantics with extendEnv=$extendEnv and transfers bytes in bounded pieces', ({ extendEnv, expected }) =>
        Effect.gen(function* () {
            const opened = MutableRef.make(Chunk.empty<ChildOpenArgs>());
            const transmitted = MutableRef.make(Chunk.empty<Uint8Array>());
            const events = MutableRef.make(Chunk.empty<string>());
            const input = new Uint8Array(LIMIT + 17).fill(11);
            input.set([91, 92, 93], LIMIT - 1);
            const ended = Promise.withResolvers<void>();
            const platform = makePlatform(
                HarnessFixture.host({
                    process: {
                        open: (args) => {
                            MutableRef.update(opened, Chunk.append(args));
                            return Promise.resolve({ token: CHILD, pid: 17 });
                        },
                        send: (args) => {
                            const binary = Option.liftPredicate(args, (value): value is Extract<typeof args, { readonly base64: string }> => 'base64' in value).pipe(Option.getOrThrowWith(() => new Error('expected binary stdin')));
                            MutableRef.update(transmitted, Chunk.append(Uint8Array.fromBase64(binary.base64)));
                            return Promise.resolve();
                        },
                        end: () => {
                            MutableRef.update(events, Chunk.append('end'));
                            ended.resolve();
                            return Promise.resolve();
                        },
                        read: () => ended.promise.then(() => ({ exit: { code: 4, signal: null } })),
                        close: () => {
                            MutableRef.update(events, Chunk.append('close'));
                            return Promise.resolve();
                        },
                    },
                }),
            );
            yield* Effect.scoped(
                Effect.gen(function* () {
                    const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
                    const child = yield* spawner.spawn(ChildProcess.make('paint', ['swatch'], { env: { COLOR: 'blue', OLD: undefined }, extendEnv, stdin: Stream.make(input) }));

                    expect(yield* child.exitCode).toBe(4);
                }).pipe(Effect.provide(platform)),
            );

            expect(Chunk.toReadonlyArray(opened.current)).toStrictEqual([expected]);
            expect(Chunk.toReadonlyArray(transmitted.current).map((piece) => piece.byteLength)).toStrictEqual([LIMIT, 17]);
            expect(Buffer.concat(Chunk.toReadonlyArray(transmitted.current))).toStrictEqual(Buffer.from(input));
            expect(Chunk.toReadonlyArray(events.current)).toStrictEqual(['end', 'close']);
        }),
    );
});

describe('Platform HTTP adapter', () => {
    it.effect.each([
        { status: 200, parts: [{ base64: 'SGVsbG8sIA==' }, { text: '世界' }], body: 'Hello, 世界' },
        { status: 204, parts: [], body: '' },
    ] satisfies readonly { readonly status: number; readonly parts: readonly HttpStreamChunk[]; readonly body: string }[])('converts stream data with status $status', ({ status, parts, body }) =>
        Effect.gen(function* () {
            const requests = MutableRef.make(Chunk.empty<string>());
            const disposed = MutableRef.make(false);
            const host = HarnessFixture.host({
                http: {
                    stream: (url) => {
                        MutableRef.update(requests, Chunk.append(url));
                        const result: HttpResponse = { status, ok: status >= 200 && status < 300, headers: { 'x-color': 'blue' }, text: '' };
                        return Object.assign(
                            (async function* (): AsyncGenerator<HttpStreamChunk, HttpResponse> {
                                yield* Stream.toAsyncIterable(Stream.fromArray(parts));
                                return result;
                            })(),
                            {
                                result: Promise.resolve(result),
                                [Symbol.asyncDispose]: () => {
                                    MutableRef.set(disposed, true);
                                    return Promise.resolve();
                                },
                            },
                        ) satisfies HookStream<HttpStreamChunk, HttpResponse>;
                    },
                },
            });
            const response = yield* HttpClient.get('https://fixture.invalid/color').pipe(Effect.provide(makePlatform(host)));

            expect(response.status).toBe(status);
            expect(response.headers['x-color']).toBe('blue');
            expect(yield* response.text).toBe(body);
            expect(Chunk.toReadonlyArray(requests.current)).toStrictEqual(['https://fixture.invalid/color']);
            expect(MutableRef.get(disposed)).toBe(true);
        }),
    );
});

describe('Platform scheduler', () => {
    it.effect('yields CPU work on advancing monotonic time even below the operation budget', () =>
        Effect.gen(function* () {
            const [fixed, advancing] = yield* Effect.all([progress(0n), progress(8_000_000n)]);

            expect(fixed).toStrictEqual({ before: 400, after: 400 });
            expect(advancing.before).toBeLessThan(fixed.before);
            expect(advancing.after).toBe(400);
        }),
    );
});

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

describe(Ledger, () => {
    it.effect.each([
        { input: { tool: 'Write', tool_use_id: 'write-1', file_path: '/fixture/one.txt', content: 'blue' }, result: { result: { filePath: '/fixture/one.txt' } }, changes: [{ path: '/fixture/one.txt', removed: false }], commit: Option.none(), background: Option.none(), end: 'Some' },
        { input: { tool: 'Edit', tool_use_id: 'edit-1', file_path: '/fixture/two.txt', old_string: 'blue', new_string: 'green' }, result: { result: { filePath: '/fixture/two.txt', staged: true } }, changes: [], commit: Option.none(), background: Option.none(), end: 'Some' },
        { input: { tool: 'Write', tool_use_id: 'write-2', file_path: '/fixture/three.txt', content: 'cyan' }, result: { result: { filePath: '/fixture/three.txt' }, isError: true }, changes: [], commit: Option.none(), background: Option.none(), end: 'Some' },
        { input: { tool: 'Bash', tool_use_id: 'bash-1', command: 'echo sample' }, result: { result: { gitOperation: { commit: { sha: 'abc123' } } } }, changes: [], commit: Option.some('abc123'), background: Option.none(), end: 'Some' },
        { input: { tool: 'Bash', tool_use_id: 'bash-2', command: 'sleep 600' }, result: { result: { backgroundTaskId: 'task-1', backgroundedByUser: true } }, changes: [], commit: Option.none(), background: Option.some({ task: 'task-1', byUser: true }), end: 'None' },
    ] satisfies readonly {
        readonly input: ToolCallInput;
        readonly result: ToolCallResult;
        readonly changes: readonly { readonly path: string; readonly removed: boolean }[];
        readonly commit: Option.Option<string>;
        readonly background: Option.Option<{ readonly task: string; readonly byUser: boolean }>;
        readonly end: Option.Option<unknown>['_tag'];
    }[])('records facts from successful tool answers only, and leaves a backgrounded call running: $input.tool_use_id', ({ input, result, changes, commit, background, end }) =>
        Effect.gen(function* () {
            const ledger = yield* Ledger.make;
            yield* ledger.track(input, Effect.succeed(result));
            yield* ledger.track(input, Effect.succeed({ result: { filePath: '/fixture/wrong.txt' } }));
            const uses = yield* SubscriptionRef.get(ledger.uses);

            expect(HashMap.size(uses)).toBe(1);
            expect(Option.getOrUndefined(HashMap.get(uses, input.tool_use_id))).toMatchObject({ tool: input.tool, changes, commit, background, end: { _tag: end } });
        }),
    );

    it.effect('records parsed invocations and their declared writes and removals without running the command', () =>
        Effect.gen(function* () {
            const host = HarnessFixture.host({ process: { open: () => Promise.reject(new Error('process.open failed: ENOENT')) }, fs: { stat: (file) => (file === '/fixture' ? Promise.resolve({ kind: 'dir', size: 0, mtimeMs: 0, isLink: false, realPath: file }) : Promise.reject(new Error('stat failed: ENOENT'))) } });
            const run = Effect.gen(function* () {
                const path = yield* Path.Path;
                const shell = yield* Shell.make({ processor });
                const ledger = yield* Ledger.make;
                const session: Bash['Service'] = {
                    shell: () => {
                        const at = { dialect: Dialect.posix('/bin/sh', {}), cwd: '/fixture' };
                        return Effect.succeed({ path, environment: Effect.succeed(at), read: (source) => shell.read(source, at), command: () => Effect.die('fixture must never build a command'), exec: () => Effect.die('fixture must never execute a command') });
                    },
                };
                yield* ledger.track({ tool: 'Bash', tool_use_id: 'parse-1', command: 'touch /fixture/new.txt; rm /fixture/old.txt' }, Effect.succeed({ result: {} })).pipe(Effect.provideService(Bash, session));
                const use = HashMap.get(yield* SubscriptionRef.get(ledger.uses), 'parse-1');

                expect(use).toMatchObject({
                    _tag: 'Some',
                    value: {
                        programs: [
                            { program: 'touch', operands: ['/fixture/new.txt'], cwd: Option.some('/fixture') },
                            { program: 'rm', operands: ['/fixture/old.txt'], cwd: Option.some('/fixture') },
                        ],
                        changes: [
                            { path: '/fixture/new.txt', removed: false },
                            { path: '/fixture/old.txt', removed: true },
                        ],
                    },
                });
            });
            yield* run.pipe(Effect.provide(makePlatform(host)));
        }),
    );
});

describe('Vite plugin manifests', () => {
    it.live('derives output entries from the manifest and preserves nested module stems', () =>
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const root = yield* fs.makeTempDirectoryScoped();
            yield* fs.makeDirectory(path.join(root, 'hooks'));
            yield* fs.writeFileString(path.join(root, 'hooks/hooks.json'), '{"modules":["./alpha.ts","./nested/beta.ts"]}');

            expect(yield* claudeCodePlugin.modules(root)).toStrictEqual({ alpha: path.join(root, 'hooks/alpha.ts'), 'nested/beta': path.join(root, 'hooks/nested/beta.ts') });
            expect(yield* claudeCodePlugin.files(root)).toStrictEqual([]);

            yield* fs.writeFileString(path.join(root, 'package.json'), '{"files":["icons/*","README.md"]}');

            expect(yield* claudeCodePlugin.files(root)).toStrictEqual(['icons/*', 'README.md']);
        }).pipe(Effect.provide(layer)),
    );

    it.live('emits a parser exactly at the resource limit', () =>
        Effect.gen(function* () {
            const built = yield* bundleParser(64 * 1024 * 1024);
            assert('output' in built);
            const parser = built.output.filter((file) => file.type === 'asset').find((file) => file.fileName === 'hooks/main.wasm');

            expect(parser?.source).toBeInstanceOf(Uint8Array);
            expect(parser?.source.length).toBe(64 * 1024 * 1024);
        }).pipe(Effect.provide(layer)),
    );

    it.live('refuses a parser one byte past the resource limit', () =>
        Effect.gen(function* () {
            const failed = yield* Effect.flip(bundleParser(64 * 1024 * 1024 + 1));

            expect(failed.message).toContain('over the 64');
        }).pipe(Effect.provide(layer)),
    );
});
