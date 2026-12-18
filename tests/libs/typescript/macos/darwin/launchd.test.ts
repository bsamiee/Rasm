import { fstatSync, openSync } from 'node:fs';
import { constants, devNull } from 'node:os';
import process from 'node:process';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf, assertNone, assertSome } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Launchd } from '@rasm/darwin/launchd';
import { Config, ConfigProvider, Duration, Effect, FileSystem, Layer, Option, PlatformError, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUNDLE = '/Applications/Demo.app';
const EXECUTABLE = `${BUNDLE}/Contents/MacOS/demo`;
const AGENTS = `${BUNDLE}/Contents/Library/LaunchAgents`;
const IDENTIFIER = 'org.example.demo';
const JOB = { Label: 'org.example.demo.agent', BundleProgram: 'Contents/MacOS/demo', ExitTimeOut: 17 };
const JOBS = { 'demo.plist': JOB };
const PREFERENCES: Record.ReadonlyRecord<string, Parameters<CoreFoundation['Service']['createValue']>[0]> = { 'network.tls': { ports: [443, 8443] }, network: { timeout: 9, tls: { ports: [80] } } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const launched = Effect.fnUntraced(function* (jobs: Record.ReadonlyRecord<string, Parameters<CoreFoundation['Service']['encodePropertyList']>[0]>) {
    const cf = yield* CoreFoundation;
    const missing = (method: string) => (path: string) => Effect.fail(PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method, pathOrDescriptor: path }));
    const plists = yield* Effect.all(
        Record.map(
            Record.mapKeys(jobs, (name): string => `${AGENTS}/${name}`),
            (job) => cf.encodePropertyList(job, 'kCFPropertyListXMLFormat_v1_0'),
        ),
    );
    return yield* Launchd.make.pipe(
        Effect.provideService(CoreFoundation, {
            ...cf,
            readBundle: (path) => Effect.succeed(path === BUNDLE ? Option.some({ info: { CFBundleIdentifier: IDENTIFIER, CFBundleShortVersionString: '3.7' }, executable: Option.some(EXECUTABLE) }) : Option.none()),
            readPreference: (domain, key) => Effect.succeed(domain === IDENTIFIER ? Record.get(PREFERENCES, key) : Option.none()),
        }),
        Effect.provide(
            FileSystem.layerNoop({
                realPath: (path) => (path === process.execPath || path === EXECUTABLE ? Effect.succeed(EXECUTABLE) : missing('realPath')(path)),
                readDirectory: (path) => (path === AGENTS ? Effect.succeed([...Record.keys(jobs), 'ignored.txt']) : missing('readDirectory')(path)),
                readFile: (path) => Option.match(Record.get(plists, path), { onNone: () => missing('readFile')(path), onSome: Effect.succeed }),
            }),
        ),
    );
});

const listing = (address: bigint, length: bigint) => (_name: unknown, descriptors: unknown, count: unknown) => {
    assertInstanceOf(descriptors, BigUint64Array);
    assertInstanceOf(count, BigUint64Array);
    descriptors.set([address]);
    count.set([length]);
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
            assert.include(job, { identifier: IDENTIFIER, version: '3.7', executable: EXECUTABLE });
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

    suite.effect(
        'runs the first program argument of a job naming no program',
        Effect.fnUntraced(function* () {
            const job = yield* launched({ 'arguments.plist': { Label: 'org.example.arguments', ProgramArguments: [EXECUTABLE, '--serve'] } });
            assertSome(job.label, 'org.example.arguments');
        }),
    );

    suite.effect(
        'reads an exit timeout of zero as none, which launchd never enforces',
        Effect.fnUntraced(function* () {
            const job = yield* launched({ 'demo.plist': { ...JOB, ExitTimeOut: 0 } });
            assertNone(job.exitTimeout);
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
            const { preferences } = yield* launched(JOBS);
            const values = yield* Config.all({ ports: Config.schema(Schema.Array(Schema.Int), ['network', 'tls', 'ports']), timeout: Config.schema(Schema.Int, ['network', 'timeout']), absent: Config.option(Config.schema(Schema.String, ['network', 'missing'])) }).pipe(
                Effect.provideService(ConfigProvider.ConfigProvider, preferences),
            );
            assert.deepStrictEqual(values, { ports: [443, 8443], timeout: 9, absent: Option.none() });
        }),
    );

    suite.effect(
        'returns every activated descriptor and frees the list launchd allocated',
        Effect.fnUntraced(function* () {
            const [{ ffi, functions }, { activateSocket }] = yield* Effect.all([Ffi, launched(JOBS)]);
            const address = ffi.getRawPointer(Int32Array.of(19, 27));
            vi.spyOn(functions, 'launch_activate_socket').mockImplementation(listing(address, 2n));
            const freed = vi.spyOn(functions, 'free').mockReturnValue(undefined);
            assertSome(yield* activateSocket('Web'), [19, 27]);
            assert.deepStrictEqual(freed.mock.calls, [[address]]);
        }),
    );

    suite.effect(
        'returns no descriptors for a socket launchd did not activate',
        Effect.fnUntraced(function* () {
            const [{ functions }, { activateSocket }] = yield* Effect.all([Ffi, launched(JOBS)]);
            vi.spyOn(functions, 'launch_activate_socket').mockReturnValue(constants.errno.ESRCH);
            assertNone(yield* activateSocket('Local'));
        }),
    );

    suite.effect(
        'reports a refused activation as PermissionDenied',
        Effect.fnUntraced(function* () {
            const [{ functions }, { activateSocket }] = yield* Effect.all([Ffi, launched(JOBS)]);
            vi.spyOn(functions, 'launch_activate_socket').mockReturnValue(constants.errno.EACCES);
            assert.include((yield* Effect.flip(activateSocket('Web'))).reason, { _tag: 'PermissionDenied', method: 'activateSocket', pathOrDescriptor: 'Web' });
        }),
    );

    suite.effect(
        'refuses a socket name holding a NUL before activating it',
        Effect.fnUntraced(function* () {
            const [{ functions }, { activateSocket }] = yield* Effect.all([Ffi, launched(JOBS)]);
            const activated = vi.spyOn(functions, 'launch_activate_socket').mockReturnValue(constants.errno.ESRCH);
            assert.strictEqual((yield* Effect.flip(activateSocket('Local\0extra'))).reason._tag, 'BadArgument');
            assert.deepStrictEqual(activated.mock.calls, []);
        }),
    );

    suite.effect(
        'closes the descriptors of one socket when another is inactive',
        Effect.fnUntraced(function* () {
            const { ffi, functions } = yield* Ffi;
            const descriptor = openSync(devNull, 'r');
            vi.spyOn(functions, 'free').mockReturnValue(undefined);
            vi.spyOn(functions, 'launch_activate_socket')
                .mockReturnValue(constants.errno.ESRCH)
                .mockImplementationOnce(listing(ffi.getRawPointer(Int32Array.of(descriptor)), 1n));
            const { descriptors } = yield* launched({ 'demo.plist': { ...JOB, Sockets: { First: { SockPathName: '/var/run/first' }, Second: { SockPathName: '/var/run/second' } } } });
            assertNone(descriptors);
            assert.throws(() => {
                fstatSync(descriptor);
            }, /EBADF/v);
        }),
    );
});
