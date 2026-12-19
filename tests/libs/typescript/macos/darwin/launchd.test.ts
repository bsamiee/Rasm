import { closeSync, fstatSync, openSync } from 'node:fs';
import { constants, devNull } from 'node:os';
import { join } from 'node:path';
import process from 'node:process';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf, assertNone, assertSome } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Launchd } from '@rasm/darwin/launchd';
import { Config, ConfigProvider, Duration, Effect, FileSystem, Layer, Option, PlatformError, Record, Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const JOB = { Label: 'org.example.demo.agent', BundleProgram: 'Contents/MacOS/demo', ExitTimeOut: 17 };
const BUNDLE = { path: '/Applications/Demo.app', info: { CFBundleIdentifier: 'org.example.demo', CFBundleShortVersionString: '3.7' } };
const EXECUTABLE = join(BUNDLE.path, JOB.BundleProgram);
const AGENTS = join(BUNDLE.path, 'Contents', 'Library', 'LaunchAgents');
const JOBS = { 'demo.plist': JOB };
const PREFERENCES: Record.ReadonlyRecord<string, Parameters<CoreFoundation['Service']['createValue']>[0]> = { 'network.tls': { ports: [443, 8443] }, network: { timeout: 9, tls: { ports: [80] } } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const launched = Effect.fnUntraced(function* (jobs: Record.ReadonlyRecord<string, Parameters<CoreFoundation['Service']['encodePropertyList']>[0]> = JOBS) {
    const cf = yield* CoreFoundation;
    const missing = (method: string, path: string) => Effect.fail(PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method, pathOrDescriptor: path }));
    const plists = yield* Effect.all(
        Record.map(
            Record.mapKeys(jobs, (name) => join(AGENTS, name)),
            (job) => cf.encodePropertyList(job, 'kCFPropertyListXMLFormat_v1_0'),
        ),
    );
    return yield* Launchd.make.pipe(
        Effect.provideService(CoreFoundation, {
            ...cf,
            readBundle: (path) => Effect.succeed(path === BUNDLE.path ? Option.some({ info: BUNDLE.info, executable: Option.some(EXECUTABLE) }) : Option.none()),
            readPreference: (domain, key) => Effect.succeed(domain === BUNDLE.info.CFBundleIdentifier ? Record.get(PREFERENCES, key) : Option.none()),
        }),
        Effect.provide(
            FileSystem.layerNoop({
                realPath: (path) => (path === process.execPath || path === EXECUTABLE ? Effect.succeed(EXECUTABLE) : missing('realPath', path)),
                readDirectory: (path) => (path === AGENTS ? Effect.succeed([...Record.keys(jobs), 'ignored.txt']) : missing('readDirectory', path)),
                readFile: (path) => Option.match(Record.get(plists, path), { onNone: () => missing('readFile', path), onSome: Effect.succeed }),
            }),
        ),
    );
});

const activated =
    ({ ffi }: Ffi['Service'], held: Int32Array) =>
    (...[, descriptors, count]: Parameters<Ffi['Service']['functions']['launch_activate_socket']>) => {
        assertInstanceOf(descriptors, BigUint64Array);
        assertInstanceOf(count, BigUint64Array);
        descriptors.set([ffi.getRawPointer(held)]);
        count.set([BigInt(held.length)]);
        return 0;
    };

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effect(CoreFoundation, CoreFoundation.make).pipe(Layer.provideMerge(Layer.effect(Ffi, Ffi.make))))('Launchd', (suite) => {
    suite.effect(
        'reads the enclosing bundle job that runs its executable',
        Effect.fnUntraced(function* () {
            const { functions } = yield* Ffi;
            vi.spyOn(functions, 'launch_activate_socket').mockReturnValue(constants.errno.ESRCH);
            const job = yield* launched({ 'wrong.plist': { Label: 'wrong', Program: '/usr/local/bin/unrelated' }, 'matching.plist': { ...JOB, Sockets: { Web: { SockNodeName: '127.0.0.1', SockServiceName: '8765' }, Local: [{ SockPathName: '/var/run/first.sock' }, { SockPathName: '/var/run/second.sock' }] } } });
            assert.include(job, { identifier: BUNDLE.info.CFBundleIdentifier, version: '3.7', executable: EXECUTABLE });
            assertSome(job.label, 'org.example.demo.agent');
            assertSome(job.exitTimeout, Duration.seconds(17));
            assert.deepStrictEqual(job.socketPaths, ['/var/run/first.sock', '/var/run/second.sock']);
            assertSome(
                Option.map(job.address, ({ host, port }) => ({ host: String(host), port })),
                { host: '127.0.0.1', port: 8765 },
            );
            assertNone(job.descriptors);
        }),
    );

    suite.effect.each([
        { launch: { BundleProgram: JOB.BundleProgram, Program: '/usr/local/bin/other' }, timeout: 17, expected: Option.some(Duration.seconds(17)) },
        { launch: { ProgramArguments: [EXECUTABLE, '/usr/local/bin/other'] }, timeout: 0, expected: Option.none() },
    ])(
        'identifies a job through $launch and interprets its exit timeout of $timeout seconds',
        Effect.fnUntraced(function* ({ launch, timeout, expected }) {
            const job = yield* launched({ 'candidate.plist': { Label: 'org.example.candidate', ExitTimeOut: timeout, ...launch } });
            assertSome(job.label, 'org.example.candidate');
            assert.deepStrictEqual(job.exitTimeout, expected);
        }),
    );

    suite.effect(
        'refuses two jobs running its executable',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(launched({ 'first.plist': JOB, 'second.plist': { Label: 'another', Program: EXECUTABLE } }));
            assert.include(error.reason, { _tag: 'InvalidData', method: 'make', pathOrDescriptor: EXECUTABLE });
            assert.include(error.reason.message, `${AGENTS}/first.plist and ${AGENTS}/second.plist`);
        }),
    );

    suite.effect(
        'finds no job when none runs its executable',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(launched({ 'unrelated.plist': { Label: 'unrelated', Program: '/usr/local/bin/other' } }));
            assert.include(error.reason, { _tag: 'NotFound', method: 'make', pathOrDescriptor: EXECUTABLE });
        }),
    );

    suite.effect(
        'prefers the longest dotted preference key over a nested value',
        Effect.fnUntraced(function* () {
            const { preferences } = yield* launched();
            const values = yield* Config.all({ ports: Config.schema(Schema.Array(Schema.Int), ['network', 'tls', 'ports']), timeout: Config.schema(Schema.Int, ['network', 'timeout']), absent: Config.option(Config.schema(Schema.String, ['network', 'missing'])) }).pipe(
                Effect.provideService(ConfigProvider.ConfigProvider, preferences),
            );
            assert.deepStrictEqual(values, { ports: [443, 8443], timeout: 9, absent: Option.none() });
        }),
    );

    suite.effect(
        'returns every activated descriptor and frees the list launchd allocated',
        Effect.fnUntraced(function* () {
            const [native, { activateSocket }] = yield* Effect.all([Ffi, launched()]);
            const listed = Int32Array.of(19, 27);
            vi.spyOn(native.functions, 'launch_activate_socket').mockImplementation(activated(native, listed));
            const freed = vi.spyOn(native.functions, 'free').mockReturnValue(undefined);
            assertSome(yield* activateSocket('Web'), [19, 27]);
            assert.deepStrictEqual(freed.mock.calls, [[native.ffi.getRawPointer(listed)]]);
        }),
    );

    suite.effect(
        'reports a refused activation as PermissionDenied',
        Effect.fnUntraced(function* () {
            const [{ functions }, { activateSocket }] = yield* Effect.all([Ffi, launched()]);
            vi.spyOn(functions, 'launch_activate_socket').mockReturnValue(constants.errno.EACCES);
            assert.include((yield* Effect.flip(activateSocket('Web'))).reason, { _tag: 'PermissionDenied', method: 'activateSocket', pathOrDescriptor: 'Web' });
        }),
    );

    suite.effect(
        'checks an inactive socket with launchd and rejects an embedded NUL before the call',
        Effect.fnUntraced(function* () {
            const [{ functions }, { activateSocket }] = yield* Effect.all([Ffi, launched()]);
            const called = vi.spyOn(functions, 'launch_activate_socket').mockReturnValue(constants.errno.ESRCH);
            assertNone(yield* activateSocket('Local'));
            assert.strictEqual((yield* Effect.flip(activateSocket('Local\0extra'))).reason._tag, 'BadArgument');
            assert.deepStrictEqual(
                called.mock.calls.map(([name]) => name),
                ['Local'],
            );
        }),
    );

    suite.effect(
        'closes the descriptors of one socket when another is inactive',
        Effect.fnUntraced(function* () {
            const native = yield* Ffi;
            const descriptor = yield* Effect.acquireRelease(
                Effect.sync(() => openSync(devNull, 'r')),
                (fd) => Effect.sync(() => Result.try(() => closeSync(fd))),
            );
            vi.spyOn(native.functions, 'free').mockReturnValue(undefined);
            vi.spyOn(native.functions, 'launch_activate_socket')
                .mockReturnValue(constants.errno.ESRCH)
                .mockImplementationOnce(activated(native, Int32Array.of(descriptor)));
            const { descriptors } = yield* launched({ 'demo.plist': { ...JOB, Sockets: { First: { SockPathName: '/var/run/first' }, Second: { SockPathName: '/var/run/second' } } } });
            assertNone(descriptors);
            assert.throws(() => {
                fstatSync(descriptor);
            }, /EBADF/v);
        }),
    );
});
