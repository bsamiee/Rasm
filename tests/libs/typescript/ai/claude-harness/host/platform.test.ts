import { Buffer } from 'node:buffer';
import { describe, expect, it } from '@effect/vitest';
import { makePlatform } from '@rasm/claude-harness/host/platform';
import type { ChildOpenArgs, FsReadBytesOptions, FsReadOptions, HookStream, HttpResponse, HttpStreamChunk } from 'claude-code';
import { Chunk, Clock, Config, Duration, Effect, Fiber, FileSystem, MutableRef, Number, Option, Scheduler, Stream } from 'effect';
import { HttpBody, HttpClient, HttpClientRequest } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { TestClock } from 'effect/testing';
import { FakeEngine } from '#/fake-engine';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMIT = 4 * 1024 * 1024;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    }).pipe(Effect.provide(makePlatform(FakeEngine.make())), Effect.provideService(Clock.Clock, clock), Effect.provideService(Scheduler.MaxOpsBeforeYield, 100_000));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Platform file adapter', () => {
    it.effect('reads across the transfer boundary and decodes a split UTF-8 codepoint only after joining', () =>
        Effect.gen(function* () {
            const expected = `${'a'.repeat(LIMIT - 1)}界!`;
            const bytes = new TextEncoder().encode(expected);
            const reads = MutableRef.make(Chunk.empty<FsReadOptions>());
            const platform = makePlatform(
                FakeEngine.make({
                    fs: {
                        stat: () => Promise.resolve({ size: bytes.length, mtimeMs: 17, kind: 'file', isLink: false }),
                        read: (_path, options) => {
                            const byteOptions = Option.liftPredicate(options, (value): value is FsReadBytesOptions => value?.as === 'bytes').pipe(Option.getOrThrowWith(() => new Error('non-chunked read')));
                            MutableRef.update(reads, Chunk.append(byteOptions));
                            const offset = byteOptions.offset ?? 0;
                            return Promise.resolve({ base64: bytes.subarray(offset, offset + (byteOptions.length ?? bytes.length)).toBase64() });
                        },
                    },
                }),
            );
            const fs = yield* FileSystem.FileSystem.pipe(Effect.provide(platform));

            expect(yield* fs.readFileString('/sample/text.txt')).toBe(expected);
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
                        FakeEngine.make({
                            fs: {
                                write: (path, content, options) => {
                                    MutableRef.update(attempts, Chunk.append({ path, content, options }));
                                    return Promise.resolve(options === undefined ? undefined : { isSet: false, version: 12 });
                                },
                            },
                        }),
                    ),
                ),
            );
            const failure = yield* Effect.flip(fs.writeFileString('/sample/color.txt', 'blue', { flag: 'wx' }));

            expect(failure.reason._tag).toBe('AlreadyExists');
            expect(Chunk.toReadonlyArray(attempts.current)).toStrictEqual([{ path: '/sample/color.txt', content: 'blue', options: { ifVersion: 0 } }]);
        }),
    );

    it.effect('removes a nested directory in postorder while treating a linked directory as a leaf', () =>
        Effect.gen(function* () {
            const listed = MutableRef.make(Chunk.empty<string>());
            const removed = MutableRef.make(Chunk.empty<string>());
            const fs = yield* FileSystem.FileSystem.pipe(
                Effect.provide(
                    makePlatform(
                        FakeEngine.make({
                            fs: {
                                stat: () => Promise.resolve({ kind: 'dir', size: 0, mtimeMs: 1, isLink: false }),
                                list: (folder = '') => {
                                    MutableRef.update(listed, Chunk.append(folder));
                                    return Promise.resolve(
                                        folder === '/sample/tree'
                                            ? [
                                                  { name: 'nested', kind: 'dir', isLink: false, size: 0, mtimeMs: 1 },
                                                  { name: 'link', kind: 'dir', isLink: true, size: 0, mtimeMs: 1 },
                                              ]
                                            : [{ name: 'leaf', kind: 'file', isLink: false, size: 5, mtimeMs: 1 }],
                                    );
                                },
                                remove: (path, options) => {
                                    MutableRef.update(removed, Chunk.append(path));
                                    return Promise.resolve(options === undefined ? undefined : { isDeleted: true, version: 0 });
                                },
                            },
                        }),
                    ),
                ),
            );
            yield* fs.remove('/sample/tree', { recursive: true });

            expect(new Set(listed.current)).toStrictEqual(new Set(['/sample/tree', '/sample/tree/nested']));
            expect(Chunk.toReadonlyArray(removed.current).toSorted()).toStrictEqual(['/sample/tree', '/sample/tree/link', '/sample/tree/nested', '/sample/tree/nested/leaf']);
            expect(removed.current.pipe(Chunk.toReadonlyArray).indexOf('/sample/tree/nested/leaf')).toBeLessThan(removed.current.pipe(Chunk.toReadonlyArray).indexOf('/sample/tree/nested'));
            expect(Chunk.toReadonlyArray(removed.current).at(-1)).toBe('/sample/tree');
        }),
    );

    it.effect.each([
        { message: "process.open failed to start: ENOENT: no such file or directory, posix_spawn '/missing'", expected: 'NotFound' },
        { message: 'fs.read failed: EACCES', expected: 'PermissionDenied' },
        { message: 'fs.stat failed: EEXIST: file exists', expected: 'AlreadyExists' },
        { message: 'unexpected failure without errno', expected: 'Unknown' },
    ])('reads the cause of a host failure from its text: "$message" as $expected', ({ message, expected }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem.pipe(Effect.provide(makePlatform(FakeEngine.make({ fs: { stat: () => Promise.reject(new Error(message)) } }))));
            const failure = yield* Effect.flip(fs.stat('/sample/missing'));

            expect(failure.reason._tag).toBe(expected);
        }),
    );

    it.effect.each([
        { link: 'whose target exists', target: { kind: 'file', realPath: '/sample/target' }, type: 'File' },
        { link: 'whose target is gone', target: {}, type: 'NotFound' },
    ] as const)('follows a link $link in stat alone: $type', ({ target, type }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem.pipe(Effect.provide(makePlatform(FakeEngine.make({ fs: { stat: (_path, options) => Promise.resolve({ kind: 'other', size: 0, mtimeMs: 1, isLink: true, ...(options?.resolve === true && target) }) } }))));
            const followed = yield* fs.stat('/sample/link').pipe(Effect.match({ onSuccess: (info) => info.type, onFailure: ({ reason }) => reason._tag }));

            expect([(yield* fs.lstat('/sample/link')).type, followed]).toStrictEqual(['SymbolicLink', type]);
        }),
    );

    it.effect('removes a missing file without failing only by force', () =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem.pipe(Effect.provide(makePlatform(FakeEngine.make({ fs: { remove: () => Promise.reject(new Error('fs.remove failed: ENOENT')) } }))));

            expect((yield* Effect.flip(fs.remove('/sample/missing'))).reason._tag).toBe('NotFound');

            yield* fs.remove('/sample/missing', { force: true });
        }),
    );

    it.effect('refuses to append, which the host cannot do', () =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem.pipe(Effect.provide(makePlatform(FakeEngine.make())));

            expect((yield* Effect.flip(fs.writeFileString('/sample/log.txt', 'line', { flag: 'a' }))).reason._tag).toBe('BadArgument');
        }),
    );
});

describe('Platform process adapter', () => {
    it.effect.each([
        { extendEnv: false, expected: { argv: ['env', '-i', '--', 'COLOR=blue', 'paint', 'swatch'] } },
        { extendEnv: true, expected: { argv: ['env', '-u', 'OLD', '--', 'paint', 'swatch'], env: { COLOR: 'blue' } } },
    ])('opens a child with extendEnv $extendEnv and sends its input in pieces the host takes', ({ extendEnv, expected }) =>
        Effect.gen(function* () {
            const opened = MutableRef.make(Chunk.empty<ChildOpenArgs>());
            const transmitted = MutableRef.make(Chunk.empty<Uint8Array>());
            const events = MutableRef.make(Chunk.empty<string>());
            const input = new Uint8Array(LIMIT + 17).fill(11);
            input.set([91, 92, 93], LIMIT - 1);
            const ended = Promise.withResolvers<void>();
            const platform = makePlatform(
                FakeEngine.make({
                    process: {
                        open: (args) => {
                            MutableRef.update(opened, Chunk.append(args));
                            return Promise.resolve({ token: FakeEngine.child, pid: 17 });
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

    it.effect('kills a child still running once the time to end by itself is up, and tells the signal that ended it', () =>
        Effect.gen(function* () {
            const signals = MutableRef.make(Chunk.empty<string>());
            const asked = Promise.withResolvers<void>();
            const exited = Promise.withResolvers<{ readonly exit: { readonly code: null; readonly signal: string } }>();
            const answers = new Map<string, () => void>([
                ['SIGTERM', asked.resolve],
                [
                    'SIGKILL',
                    () => {
                        exited.resolve({ exit: { code: null, signal: 'SIGKILL' } });
                    },
                ],
            ]);
            const platform = makePlatform(
                FakeEngine.make({
                    process: {
                        open: () => Promise.resolve({ token: FakeEngine.child, pid: 19 }),
                        read: () => exited.promise,
                        signal: ({ signal }) => {
                            MutableRef.update(signals, Chunk.append(signal));
                            answers.get(signal)?.();
                            return Promise.resolve();
                        },
                        close: () => Promise.resolve(),
                    },
                }),
            );
            yield* Effect.gen(function* () {
                const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
                const child = yield* spawner.spawn(ChildProcess.make('paint', []));
                const killing = yield* Effect.forkChild(child.kill({ forceKillAfter: Duration.seconds(2) }));
                yield* Effect.promise(() => asked.promise);
                yield* TestClock.adjust('1999 millis');

                expect(Chunk.toReadonlyArray(signals.current)).toStrictEqual(['SIGTERM']);

                yield* TestClock.adjust('1 millis');
                yield* Fiber.join(killing);

                expect(Chunk.toReadonlyArray(signals.current)).toStrictEqual(['SIGTERM', 'SIGKILL']);
                expect(yield* child.exitStatus).toStrictEqual({ _tag: 'Signaled', signal: 'SIGKILL' });
                expect((yield* Effect.flip(child.exitCode)).reason._tag).toBe('Unknown');
            }).pipe(Effect.scoped, Effect.provide(platform));
        }),
    );

    it.effect('refuses to run a command through a shell, opening no child', () =>
        Effect.gen(function* () {
            const { opened, noun } = FakeEngine.children(() => ({}));
            const refused = yield* ChildProcessSpawner.ChildProcessSpawner.use((spawner) => spawner.spawn(ChildProcess.make('paint', [], { shell: true }))).pipe(Effect.flip, Effect.scoped, Effect.provide(makePlatform(FakeEngine.make({ process: noun }))));

            expect(refused.reason._tag).toBe('BadArgument');
            expect(MutableRef.get(opened)).toStrictEqual([]);
        }),
    );
});

describe('Platform HTTP, store, and config adapters', () => {
    it.effect.each([
        { status: 200, parts: [{ base64: 'SGVsbG8sIA==' }, { text: '世界' }], body: 'Hello, 世界' },
        { status: 204, parts: [], body: '' },
    ] satisfies readonly { readonly status: number; readonly parts: readonly HttpStreamChunk[]; readonly body: string }[])('reads a streamed response of status $status whole, and closes the stream', ({ status, parts, body }) =>
        Effect.gen(function* () {
            const requests = MutableRef.make(Chunk.empty<string>());
            const disposed = MutableRef.make(false);
            const host = FakeEngine.make({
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
            const response = yield* HttpClient.get('https://sample.invalid/color').pipe(Effect.provide(makePlatform(host)));

            expect(response.status).toBe(status);
            expect(response.headers['x-color']).toBe('blue');
            expect(yield* response.text).toBe(body);
            expect(Chunk.toReadonlyArray(requests.current)).toStrictEqual(['https://sample.invalid/color']);
            expect(MutableRef.get(disposed)).toBe(true);
        }),
    );

    it.effect('refuses to send a body it cannot encode', () =>
        Effect.gen(function* () {
            const request = HttpClientRequest.post('https://sample.invalid/raw').pipe(HttpClientRequest.setBody(HttpBody.raw({ any: true })));
            const refused = yield* HttpClient.execute(request).pipe(Effect.flip, Effect.provide(makePlatform(FakeEngine.make())));

            expect(refused.reason._tag).toBe('EncodeError');
        }),
    );

    it.effect('reads a stored value that is no text as absent, and clears it with the rest', () =>
        Effect.gen(function* () {
            const backing = FakeEngine.store({ label: { value: 'blue', version: 1 }, count: { value: 42, version: 2 } });
            const store = yield* KeyValueStore.KeyValueStore.pipe(Effect.provide(makePlatform(FakeEngine.make({ store: backing.noun }))));

            expect([yield* store.get('label'), yield* store.get('count'), yield* store.size]).toStrictEqual(['blue', undefined, 2]);

            yield* store.clear;

            expect(yield* Effect.promise(() => backing.noun.keys())).toStrictEqual([]);
        }),
    );

    it.effect.each([
        { hookEnv: () => Promise.resolve({ SHADE: 'from environment' }), read: 'from the hook environment before plugin options', expected: { shade: 'from environment', tone: 'from options' } },
        { hookEnv: () => Promise.reject(new Error('hookEnv failed')), read: 'from plugin options where the hook environment fails', expected: { shade: 'from options', tone: 'from options' } },
    ])('reads config $read', ({ hookEnv, expected }) =>
        Effect.gen(function* () {
            const platform = makePlatform(FakeEngine.make({ process: { hookEnv } }), { SHADE: 'from options', TONE: 'from options' });

            expect(yield* Config.all({ shade: Config.String('SHADE'), tone: Config.String('TONE') }).pipe(Effect.provide(platform))).toStrictEqual(expected);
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
