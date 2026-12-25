import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, describe, expect, layer } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { Deferred, Effect, FileSystem, Layer, Path, type Schema, Stream } from 'effect';
import { HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { HeadlessSession } from '#/headless-session';

// --- [VALUES] --------------------------------------------------------------------------

const TRANSFER = 4 * 1024 * 1024;

// --- [OPERATIONS] ----------------------------------------------------------------------

const evaluate = (operation: string, ...args: readonly Schema.Json[]) => HeadlessSession.use((session) => session.evaluate(operation, ...args));
const files = Effect.all([FileSystem.FileSystem, Path.Path, HeadlessSession]);

// --- [TESTS] ---------------------------------------------------------------------------

const session = HeadlessSession.layer({ plugin: 'sample-plugin', env: { OLD: 'grey' } });

layer(session, { excludeTestServices: true })('a running session', (it) => {
    describe('files', () => {
        it.effect(
            'reads a file longer than one transfer, a character split across the two whole',
            Effect.fnUntraced(function* () {
                const [fs, path, { folder }] = yield* files;
                const text = `${'a'.repeat(TRANSFER - 1)}界!`;
                const file = path.join(folder, 'long.txt');
                yield* fs.writeFileString(file, text);

                const { value } = yield* evaluate('Files.readFileString', file);

                assert(value === text);
            }),
        );

        it.effect(
            'writes an exclusive file once, and refuses to append',
            Effect.fnUntraced(function* () {
                const [fs, path, { folder }] = yield* files;
                const file = path.join(folder, 'once.txt');
                const write = (text: string, flag: string) => evaluate('Files.writeFileString', file, text, { flag });

                expect([yield* write('blue', 'wx'), yield* write('red', 'wx'), yield* write('green', 'a')]).toMatchObject([{}, { failure: { _tag: 'AlreadyExists' } }, { failure: { _tag: 'BadArgument' } }]);
                expect(yield* fs.readFileString(file)).toBe('blue');
            }),
        );

        it.effect(
            'removes a folder with all it holds, but nothing a link in it names',
            Effect.fnUntraced(function* () {
                const [fs, path, { folder }] = yield* files;
                const tree = path.join(folder, 'tree');
                const outside = path.join(folder, 'outside');
                yield* Effect.forEach([path.join(tree, 'nested'), outside], (at) => fs.makeDirectory(at, { recursive: true }));
                yield* Effect.forEach([path.join(tree, 'nested', 'leaf'), path.join(outside, 'kept')], (at) => fs.writeFileString(at, 'blue'));
                yield* fs.symlink(outside, path.join(tree, 'link'));

                expect(yield* evaluate('Files.remove', tree, { recursive: true })).toStrictEqual({});
                expect([yield* fs.exists(tree), yield* fs.readDirectory(outside)]).toStrictEqual([false, ['kept']]);
            }),
        );

        it.effect(
            'removes a missing file without failing only by force',
            Effect.fnUntraced(function* () {
                const [, path, { folder }] = yield* files;
                const missing = path.join(folder, 'missing');

                expect([yield* evaluate('Files.remove', missing), yield* evaluate('Files.remove', missing, { force: true })]).toMatchObject([{ failure: { _tag: 'NotFound' } }, {}]);
            }),
        );

        it.effect(
            'follows a link in stat alone, and finds nothing behind one whose target is gone',
            Effect.fnUntraced(function* () {
                const [fs, path, { folder }] = yield* files;
                const target = path.join(folder, 'target');
                const link = path.join(folder, 'link');
                const dangling = path.join(folder, 'dangling');
                yield* fs.writeFileString(target, 'blue');
                yield* fs.symlink(target, link);
                yield* fs.symlink(path.join(folder, 'gone'), dangling);

                expect(yield* Effect.all([evaluate('Files.stat', link), evaluate('Files.lstat', link), evaluate('Files.stat', dangling), evaluate('Files.lstat', dangling)])).toMatchObject([
                    { value: { type: 'File' } },
                    { value: { type: 'SymbolicLink' } },
                    { failure: { _tag: 'NotFound' } },
                    { value: { type: 'SymbolicLink' } },
                ]);
            }),
        );

        it.effect(
            'names why the host could not read a file or start a program',
            Effect.fnUntraced(function* () {
                const [fs, path, { folder }] = yield* files;
                const locked = path.join(folder, 'locked');
                const plain = path.join(folder, 'plain');
                yield* fs.writeFileString(plain, 'blue');
                yield* fs.writeFileString(locked, 'blue');
                yield* fs.chmod(locked, 0);
                const reasons = yield* Effect.forEach(
                    [
                        ['Files.stat', path.join(folder, 'missing')],
                        ['Files.readFileString', locked],
                        ['Files.readFileString', folder],
                        ['Files.readDirectory', plain],
                        ['Processes.run', 'no-such-program'],
                    ] as const,
                    ([operation, subject]) => evaluate(operation, subject),
                );

                expect(reasons).toMatchObject(['NotFound', 'PermissionDenied', 'BadResource', 'BadResource', 'NotFound'].map((_tag) => ({ failure: { _tag } })));
            }),
        );
    });

    describe('programs and stored values', () => {
        it.effect(
            "gives a program the variables named alone, or the session's with those over them",
            Effect.fnUntraced(function* () {
                const [alone, extended] = yield* Effect.all([evaluate('Processes.environment', false), evaluate('Processes.environment', true)]);

                expect(alone).toStrictEqual({ value: 'COLOR=blue\n' });
                expect(extended.value).toMatch(/^COLOR=blue$/mv);
                expect(extended.value).toMatch(/^HOME=/mv);
                expect(extended.value).not.toMatch(/^OLD=/mv);
            }),
        );

        it.effect(
            'sends a program input longer than one transfer whole and ends it',
            Effect.fnUntraced(function* () {
                const size = TRANSFER + 17;
                const { stdout } = yield* runProcess(['cksum'], { stdin: Stream.make(new Uint8Array(size).fill(11)) });

                expect(yield* evaluate('Processes.count', size)).toStrictEqual({ value: stdout });
            }),
        );

        it.effect(
            'kills a program that ignores its end signal once the time to end by itself is up',
            Effect.fnUntraced(function* () {
                expect(yield* evaluate('Processes.kill')).toStrictEqual({ value: { status: { _tag: 'Signaled', signal: 'SIGKILL' }, hasWaited: true } });
            }),
        );

        it.effect(
            'refuses to run a program through a shell',
            Effect.fnUntraced(function* () {
                expect(yield* evaluate('Processes.shell')).toMatchObject({ failure: { _tag: 'BadArgument' } });
            }),
        );

        it.effect(
            'keeps key-value entries apart from the values a mod stores, so clearing them leaves those',
            Effect.fnUntraced(function* () {
                yield* evaluate('Total.set', 42);
                yield* evaluate('KeyValues.set', 'label', 'blue');

                expect(yield* Effect.forEach([['KeyValues.get', 'label'], ['KeyValues.get', 'total'], ['KeyValues.size']] as const, ([operation, ...args]) => evaluate(operation, ...args))).toStrictEqual([{ value: 'blue' }, {}, { value: 1 }]);

                yield* evaluate('KeyValues.clear');

                expect([yield* evaluate('KeyValues.size'), yield* evaluate('Total.read')]).toStrictEqual([{ value: 0 }, { value: { _id: 'Option', _tag: 'Some', value: 42 } }]);
            }),
        );

        it.effect(
            'lets timers run during long work of few steps',
            Effect.fnUntraced(function* () {
                const { value } = yield* evaluate('Scheduler.ticksDuring', 30, 30_000);

                expect(value).toBeGreaterThan(2);
            }),
        );
    });

    describe('requests', () => {
        it.effect(
            'sends whole bodies, reads whole answers, refuses a body it cannot encode, and closes a request it gave up',
            Effect.fnUntraced(
                function* () {
                    const [stalled, abandoned] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
                    const size = Effect.gen(function* () {
                        const request = yield* HttpServerRequest.HttpServerRequest;
                        const body = new Uint8Array(yield* request.arrayBuffer);
                        return HttpServerResponse.text(`${body.byteLength} ${body.at(-1)}`);
                    });
                    const routes = Layer.mergeAll(
                        HttpRouter.add('GET', '/color', HttpServerResponse.text('Hello, 世界', { headers: { 'x-color': 'blue' } })),
                        HttpRouter.add('GET', '/empty', HttpServerResponse.empty({ status: 204 })),
                        HttpRouter.add('POST', '/size', size),
                        HttpRouter.add(
                            'GET',
                            '/stall',
                            Deferred.succeed(stalled, undefined).pipe(
                                Effect.andThen(Effect.never),
                                Effect.onInterrupt(() => Deferred.succeed(abandoned, undefined)),
                            ),
                        ),
                    );
                    yield* Layer.build(HttpRouter.serve(routes, { disableListenLog: true, disableLogger: true }));
                    const address = yield* HttpServer.addressFormattedWith((formatted) => Effect.succeed(formatted));

                    expect(yield* evaluate('Http.get', `${address}/color`)).toStrictEqual({ value: { status: 200, color: 'blue', body: 'Hello, 世界' } });
                    expect(yield* evaluate('Http.get', `${address}/empty`)).toStrictEqual({ value: { status: 204, body: '' } });
                    expect(yield* evaluate('Http.send', `${address}/size`, TRANSFER - 1)).toStrictEqual({ value: `${TRANSFER} 8` });
                    expect(yield* evaluate('Http.raw', `${address}/size`)).toMatchObject({ failure: { _tag: 'EncodeError' } });

                    yield* evaluate('Http.abandon', `${address}/stall`);
                    yield* Effect.all([Deferred.await(stalled), Deferred.await(abandoned)]);
                },
                Effect.scoped,
                Effect.provide(layerTest),
            ),
        );
    });
});
