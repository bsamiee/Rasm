import { createServer } from 'node:http';
import { layerServer, layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, expect, layer } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { Array, Deferred, Effect, FileSystem, Layer, Path, PathFilter, Queue, Schema, Stream } from 'effect';
import { HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { PluginSession } from '#/plugin-session';
import { organizeFiles } from '#/sample-plugin/hooks/organize-files';

// --- [FIXTURES] ------------------------------------------------------------------------

const TRANSFER = 4 * 1024 * 1024;

const { evaluate, runsAfter } = PluginSession;

const decodeId = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.FiniteFromString }));
const decodeText = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.String }));

const files = Effect.all([FileSystem.FileSystem, Path.Path, PluginSession]);
const serve = <E, R>(routes: Layer.Layer<never, E, R>) => HttpRouter.serve(routes, { disableListenLog: true, disableLogger: true });

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.merge(PluginSession.layer({ plugin: 'sample-plugin', env: { OLD: 'grey' } }), layerTest), { excludeTestServices: true })('files, programs, values and requests of a running session', (it) => {
    // --- [FILE_SYSTEM]

    it.effect(
        'reads a file longer than one transfer, a character split across the two whole',
        Effect.fnUntraced(function* () {
            const [fs, path, { folder }] = yield* files;
            const text = `${'a'.repeat(TRANSFER - 1)}界!`;
            const file = path.join(folder, 'long.txt');
            yield* fs.writeFileString(file, text);
            const outcome = yield* evaluate('Files.readFileString', file);

            assert('value' in outcome && outcome.value === text);
        }),
    );

    it.effect(
        'makes, copies, streams and drops files as Node does',
        Effect.fnUntraced(function* () {
            const [fs, path, { folder }] = yield* files;
            const roots = [path.join(folder, 'mod'), path.join(folder, 'node')] as const;
            const ranges = [{}, { offset: TRANSFER - 5, bytesToRead: 10 }, { offset: TRANSFER + 11 }, { offset: TRANSFER * 2 }, { bytesToRead: 0 }];
            yield* Effect.forEach(roots, (root) =>
                Effect.andThen(
                    fs.makeDirectory(root),
                    fs.writeFile(
                        path.join(root, 'long'),
                        Uint8Array.from({ length: TRANSFER + 17 }, (_, index) => index % 251),
                    ),
                ),
            );
            const outcome = yield* evaluate('Folders.organize', roots[0], ranges);
            const expected = yield* organizeFiles(roots[1], ranges);
            const trees = yield* Effect.forEach(roots, (root) => Effect.flatMap(fs.glob(PathFilter.select('**', { dot: true }), { root }), (names) => Effect.forEach(names, (name) => Effect.map(Effect.option(fs.readFileString(path.join(root, name))), (text) => [name, name === 'long' ? 'long' : text]))));

            expect(outcome).toStrictEqual({ value: expected });
            expect(trees[0]).toStrictEqual(trees[1]);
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
            yield* Effect.forEach([path.join(tree, 'nested'), outside], (directory) => fs.makeDirectory(directory, { recursive: true }));
            yield* Effect.forEach([path.join(tree, 'nested', 'leaf'), path.join(outside, 'kept')], (file) => fs.writeFileString(file, 'blue'));
            yield* fs.symlink(outside, path.join(tree, 'link'));

            expect(yield* evaluate('Files.remove', tree, { recursive: true })).toStrictEqual({});
            expect([yield* fs.exists(tree), yield* fs.readDirectory(outside)]).toStrictEqual([false, ['kept']]);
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
        'reports the cause of failed file reads and removals',
        Effect.fnUntraced(function* () {
            const [fs, path, { folder }] = yield* files;
            const locked = path.join(folder, 'locked');
            const plain = path.join(folder, 'plain');
            const missing = path.join(folder, 'missing');
            yield* fs.writeFileString(plain, 'blue');
            yield* fs.writeFileString(locked, 'blue');
            yield* fs.chmod(locked, 0);
            const reasons = yield* Effect.all([evaluate('Files.stat', missing), evaluate('Files.remove', missing), evaluate('Files.remove', missing, { force: true }), evaluate('Files.readFileString', locked), evaluate('Files.readFileString', folder), evaluate('Files.readDirectory', plain)]);

            expect(reasons).toMatchObject(['NotFound', 'NotFound', undefined, 'PermissionDenied', 'BadResource', 'BadResource'].map((_tag) => (_tag === undefined ? {} : { failure: { _tag } })));
        }),
    );

    // --- [PROCESSES]

    it.effect(
        'distinguishes a missing executable from a program that exits 127 with and without inherited trace variables',
        Effect.fnUntraced(function* () {
            const session = yield* PluginSession.make({ plugin: 'sample-plugin', env: { TRACEPARENT: 'stale', BAGGAGE: 'tenant=old' } });
            const missing = 'no-such-program';
            yield* Effect.forEach([evaluate, session.evaluate], (run) =>
                Effect.gen(function* () {
                    expect(yield* run('Processes.run', missing)).toMatchObject({ failure: { _tag: 'NotFound', pathOrDescriptor: missing } });
                    expect(yield* run('Processes.run', 'env', '--', missing)).toStrictEqual({ failure: { _tag: 'Exited', code: 127 } });
                }),
            );

            const variables = yield* Effect.flatMap(session.evaluate('Processes.run', 'env'), decodeText);

            expect(variables.value).not.toMatch(/^(?:BAGGAGE|TRACEPARENT)=/mv);
            expect(yield* evaluate('Processes.shell')).toMatchObject({ failure: { _tag: 'BadArgument' } });
        }),
    );

    it.effect(
        "gives a program the variables named alone, or the session's with those over them",
        Effect.fnUntraced(function* () {
            const alone = yield* evaluate('Processes.environment', false);
            const { value } = yield* Effect.flatMap(evaluate('Processes.environment', true), decodeText);
            const extended = value.split('\n');
            const names = extended.map((line) => line.split('=', 1)[0]);

            expect(alone).toStrictEqual({ value: 'COLOR=blue' });
            expect(extended).toContain('COLOR=blue');
            expect(names).toContain('HOME');
            expect(names).not.toContain('OLD');
        }),
    );

    it.effect(
        'sends a program input longer than one transfer whole and ends it',
        Effect.fnUntraced(function* () {
            const size = TRANSFER + 17;
            const { text } = yield* runProcess(['cksum'], { stdin: Stream.make(new Uint8Array(size).fill(11)) });

            expect(yield* evaluate('Processes.count', size)).toStrictEqual({ value: text });
        }),
    );

    it.effect(
        'kills a program that ignores its end signal once the time to end by itself is up',
        Effect.fnUntraced(function* () {
            expect(yield* evaluate('Processes.kill')).toStrictEqual({ value: { status: { _tag: 'Signaled', signal: 'SIGKILL' }, hasWaited: true } });
        }),
    );

    it.effect(
        'finds the file a program holds open for writing, with Claude Code itself among the processes searched',
        Effect.fnUntraced(function* () {
            const [, path, { folder }] = yield* files;
            const file = path.join(folder, 'held.log');
            const paths: unknown = expect.arrayContaining([file]);

            expect(yield* evaluate('Processes.filesHeldOpen', file)).toStrictEqual({ value: { searched: 2, paths } });
        }),
    );

    it.effect(
        'ends a program with the scope that started it',
        Effect.fnUntraced(function* () {
            const { value } = yield* Effect.flatMap(evaluate('Processes.idOfClosed'), decodeId);

            expect(yield* runsAfter(value, '10 seconds')).toBe(false);
        }),
    );

    // --- [PERSISTENCE]

    it.effect(
        'keeps key-value entries apart from the values a mod stores, so clearing them leaves those',
        Effect.fnUntraced(function* () {
            yield* evaluate('Total.set', 42);
            yield* evaluate('KeyValues.set', 'label', 'blue');

            expect(yield* Effect.all([evaluate('KeyValues.get', 'label'), evaluate('KeyValues.get', 'total'), evaluate('KeyValues.size')])).toStrictEqual([{ value: 'blue' }, {}, { value: 1 }]);

            yield* evaluate('KeyValues.clear');

            expect(yield* Effect.all([evaluate('KeyValues.size'), evaluate('Total.read')])).toStrictEqual([{ value: 0 }, { value: { _id: 'Option', _tag: 'Some', value: 42 } }]);
        }),
    );

    // --- [SCHEDULING]

    it.effect(
        'lets timers run during long work of few steps',
        Effect.fnUntraced(function* () {
            const outcome = yield* evaluate('Scheduler.ticksDuring', 30, 30_000);

            assert('value' in outcome);

            expect(outcome.value).toBeGreaterThan(2);
        }),
    );

    // --- [HTTP]

    it.effect(
        'sends whole bodies up to what one request holds, refuses the rest before they leave, and closes a request it gave up',
        Effect.fnUntraced(function* () {
            const [stalled, abandoned, received] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>(), Queue.unbounded<string>()]);
            const size = Effect.gen(function* () {
                const request = yield* HttpServerRequest.HttpServerRequest;
                const body = new Uint8Array(yield* request.arrayBuffer);
                const answer = `${request.headers['content-type']?.split(';', 1)[0] ?? ''} ${body.byteLength}`;
                yield* Queue.offer(received, answer);
                return HttpServerResponse.text(answer);
            });
            const routes = Layer.mergeAll(
                HttpRouter.add('GET', '/color', HttpServerResponse.text('Hello, 世界', { headers: { 'x-color': 'blue' } })),
                HttpRouter.add('GET', '/empty', HttpServerResponse.empty({ status: 204 })),
                HttpRouter.add('GET', '/moved', HttpServerResponse.redirect('/color')),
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
            yield* Layer.build(serve(routes));
            const address = yield* HttpServer.addressFormattedWith((formatted) => Effect.succeed(formatted));
            const color = { value: { status: 200, color: 'blue', body: 'Hello, 世界' } };

            expect(yield* Effect.all([evaluate('Http.get', `${address}/color`), evaluate('Http.get', `${address}/empty`), evaluate('Http.get', `${address}/moved`), evaluate('Http.get', `${address}/moved`, { redirect: 'manual' })])).toMatchObject([
                color,
                { value: { status: 204, body: '' } },
                color,
                { value: { status: 302 } },
            ]);

            const kinds = ['bytes', 'stream', 'form'];
            const form: unknown = expect.stringMatching(/^multipart\/form-data \d{3}$/v);
            const replies = yield* Effect.forEach(kinds, (kind) => Effect.all([evaluate('Http.send', `${address}/size`, kind, kind === 'form' ? 11 : TRANSFER), evaluate('Http.send', `${address}/size`, kind, TRANSFER + 1)]));
            const unencodable = yield* evaluate('Http.raw', `${address}/size`);

            expect(replies).toMatchObject([
                [{ value: `application/octet-stream ${TRANSFER}` }, { failure: { _tag: 'EncodeError' } }],
                [{ value: `application/octet-stream ${TRANSFER}` }, { failure: { _tag: 'EncodeError' } }],
                [{ value: form }, { failure: { _tag: 'EncodeError' } }],
            ]);
            expect(unencodable).toMatchObject({ failure: { _tag: 'EncodeError' } });
            expect(yield* Queue.clear(received)).toHaveLength(Array.length(kinds));

            yield* evaluate('Http.abandon', `${address}/stall`);
            yield* Effect.all([Deferred.await(stalled), Deferred.await(abandoned)]);
        }),
    );

    it.effect(
        'asks a server that listens on a socket of the machine',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const socket = path.join(yield* fs.makeTempDirectoryScoped(), 'server.sock');
            const routes = serve(HttpRouter.add('GET', '/color', HttpServerResponse.text('cobalt')));
            yield* Layer.build(Layer.provide(routes, layerServer(createServer, { path: socket })));

            expect(yield* evaluate('Http.get', 'http://localhost/color', { socketPath: socket })).toMatchObject({ value: { status: 200, body: 'cobalt' } });
        }, Effect.provide(nodeServices)),
    );
});
