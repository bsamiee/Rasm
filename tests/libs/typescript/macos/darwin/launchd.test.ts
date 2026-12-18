import { closeSync, fstatSync, mkdtempSync, openSync, rmSync } from 'node:fs';
import { constants, tmpdir } from 'node:os';
import { join } from 'node:path';
import process from 'node:process';
import { assert, describe, it, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Launchd } from '@rasm/darwin/launchd';
import { Config, ConfigProvider, Duration, Effect, FileSystem, Function, Option, PlatformError, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUNDLE = '/fixture/Demo.app';
const EXECUTABLE = `${BUNDLE}/Contents/MacOS/demo`;
const AGENTS = `${BUNDLE}/Contents/Library/LaunchAgents`;
const IDENTIFIER = 'org.example.demo';
const JOB = { Label: 'fixture.job', BundleProgram: 'Contents/MacOS/demo', ExitTimeOut: 17 };
const DEFAULT_JOBS = { 'demo.plist': JOB };
const PREFERENCES: Readonly<Record<string, Parameters<CoreFoundation['Service']['createValue']>[0]>> = { 'network.tls': { ports: [443, 8443] }, network: { timeout: 9, tls: { ports: [80] } } };

// --- [OPERATIONS] ----------------------------------------------------------------------

const notFound = (method: string, pathOrDescriptor: string) => PlatformError.systemError({ _tag: 'NotFound', module: 'fixture', method, pathOrDescriptor });

const fixture = Effect.fnUntraced(function* (jobs: Readonly<Record<string, Parameters<CoreFoundation['Service']['encodePropertyList']>[0]>> = DEFAULT_JOBS) {
    const native = yield* Ffi.make;
    const cf = yield* CoreFoundation.make.pipe(Effect.provideService(Ffi, native));
    const encoded = yield* Effect.forEach(Record.toEntries(jobs), ([name, job]) => Effect.map(cf.encodePropertyList(job, 'kCFPropertyListXMLFormat_v1_0'), (bytes) => [`${AGENTS}/${name}`, bytes] as const));
    const files: Readonly<Record<string, Uint8Array>> = Record.fromEntries(encoded);
    const fs = FileSystem.make(
        FileSystem.makeNoop({
            realPath: (path) => (path === process.execPath || path === EXECUTABLE ? Effect.succeed(EXECUTABLE) : Effect.fail(notFound('realPath', path))),
            readDirectory: (path) => (path === AGENTS ? Effect.succeed([...Record.keys(jobs), 'ignored.txt']) : Effect.fail(notFound('readDirectory', path))),
            readFile: (path) => Effect.fromOption(Record.get(files, path), () => notFound('readFile', path)),
        }),
    );
    const allocated = new Map<bigint, Int32Array>();
    const free = vi.spyOn(native.functions, 'free').mockImplementation((pointer) => {
        assert.isTrue(typeof pointer === 'bigint' && allocated.delete(pointer));
    });
    const activation = vi.spyOn(native.functions, 'launch_activate_socket').mockReturnValue(constants.errno.ESRCH);
    const preferences = vi.fn<CoreFoundation['Service']['readPreference']>((domain, key) => {
        assert.strictEqual(domain, IDENTIFIER);
        return Effect.succeed(Record.get(PREFERENCES, key));
    });
    const service = Launchd.make.pipe(
        Effect.provideService(Ffi, {
            ...native,
            ffi: {
                ...native.ffi,
                toArrayBuffer: (pointer, length) => {
                    const bytes = allocated.get(pointer);
                    assertInstanceOf(bytes, Int32Array);
                    assert.strictEqual(length, bytes.byteLength);
                    return Int32Array.from(bytes).buffer;
                },
            },
        }),
        Effect.provideService(CoreFoundation, { ...cf, readBundle: (path) => Effect.succeed(path === BUNDLE ? Option.some({ info: { CFBundleIdentifier: IDENTIFIER, CFBundleShortVersionString: '3.7' }, executable: Option.some(EXECUTABLE) }) : Option.none()), readPreference: preferences }),
        Effect.provideService(FileSystem.FileSystem, fs),
    );
    return { service, activation, free, allocated };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Darwin launchd', () => {
    it.live('selects the enclosing job for the executable and decodes its declared endpoints and exit timeout', () =>
        Effect.gen(function* () {
            const { service } = yield* fixture({ 'wrong.plist': { Label: 'wrong', Program: '/fixture/unrelated' }, 'matching.plist': { ...JOB, Sockets: { Web: { SockNodeName: '127.0.0.1', SockServiceName: '8765' }, Local: [{ SockPathName: '/fixture/first.sock' }, { SockPathName: '/fixture/second.sock' }] } } });
            const job = yield* service;
            assert.include(job, { identifier: IDENTIFIER, version: '3.7', executable: EXECUTABLE });
            assert.deepStrictEqual(job.label, Option.some('fixture.job'));
            assert.deepStrictEqual(job.exitTimeout, Option.some(Duration.seconds(17)));
            assert.deepStrictEqual(job.socketPaths, ['/fixture/first.sock', '/fixture/second.sock']);
            assert.deepStrictEqual(
                Option.map(job.address, ({ host, port }) => ({ host: String(host), port })),
                Option.some({ host: '127.0.0.1', port: 8765 }),
            );
            assert.deepStrictEqual(job.descriptors, Option.none());
        }),
    );

    it.live('refuses ambiguous enclosing jobs that each name the current executable', () =>
        Effect.gen(function* () {
            const { service } = yield* fixture({ 'first.plist': JOB, 'second.plist': { Label: 'another', Program: EXECUTABLE } });
            const error = yield* Effect.flip(service);
            assert.include(error.reason, { _tag: 'InvalidData', method: 'make', pathOrDescriptor: EXECUTABLE });
            assert.include(error.reason.message, 'first.plist');
            assert.include(error.reason.message, 'second.plist');
        }),
    );

    it.live('returns NotFound when no enclosing job runs the executable', () =>
        Effect.gen(function* () {
            const { service } = yield* fixture({ 'unrelated.plist': { Label: 'unrelated', Program: '/fixture/other' } });
            const error = yield* Effect.flip(service);
            assert.include(error.reason, { _tag: 'NotFound', method: 'make', pathOrDescriptor: EXECUTABLE });
        }),
    );

    it.live('prefers the longest dotted preference and falls back to a nested object', () =>
        Effect.gen(function* () {
            const { service } = yield* fixture();
            const job = yield* service;
            const values = yield* Config.all({ ports: Config.schema(Schema.Array(Schema.Int), ['network', 'tls', 'ports']), timeout: Config.schema(Schema.Int, ['network', 'timeout']), absent: Config.option(Config.schema(Schema.String, ['network', 'missing'])) }).pipe(
                Effect.provideService(ConfigProvider.ConfigProvider, job.preferences),
            );
            assert.deepStrictEqual(values, { ports: [443, 8443], timeout: 9, absent: Option.none() });
        }),
    );

    it.live('returns every activated descriptor and releases the native descriptor array', () =>
        Effect.gen(function* () {
            const { service, activation, free, allocated } = yield* fixture();
            const job = yield* service;
            activation.mockImplementation((name, listed, count) => {
                assert.strictEqual(name, 'Web');
                assertInstanceOf(listed, BigUint64Array);
                assertInstanceOf(count, BigUint64Array);
                allocated.set(55n, Int32Array.of(19, 27));
                listed.set([55n]);
                count.set([2n]);
                return 0;
            });
            assert.deepStrictEqual(yield* job.activateSocket('Web'), Option.some([19, 27]));
            assert.deepStrictEqual(free.mock.calls, [[55n]]);
            assert.strictEqual(allocated.size, 0);
        }),
    );

    it.live('treats an inactive launchd socket as absent and rejects a NUL name before activation', () =>
        Effect.gen(function* () {
            const { service, activation } = yield* fixture();
            const job = yield* service;
            assert.deepStrictEqual(yield* job.activateSocket('Local'), Option.none());
            assert.strictEqual((yield* Effect.flip(job.activateSocket('Local\0extra'))).reason._tag, 'BadArgument');
            assert.deepStrictEqual(
                activation.mock.calls.map(([name]) => name),
                ['Local'],
            );
        }),
    );

    it.live('propagates a refused activation as a POSIX permission error instead of absence', () =>
        Effect.gen(function* () {
            const { service, activation } = yield* fixture();
            const job = yield* service;
            activation.mockReturnValue(constants.errno.EACCES);
            const error = yield* Effect.flip(job.activateSocket('Web'));
            assert.include(error.reason, { _tag: 'PermissionDenied', method: 'activateSocket', pathOrDescriptor: 'Web' });
        }),
    );

    it.live('closes descriptors already acquired if another declared socket cannot be activated', () =>
        Effect.gen(function* () {
            const folder = yield* Effect.acquireRelease(
                Effect.sync(() => mkdtempSync(join(tmpdir(), 'launchd-'))),
                (held) => Effect.sync(() => rmSync(held, { recursive: true, force: true })),
            );
            const descriptor = yield* Effect.acquireRelease(
                Effect.sync(() => openSync(join(folder, 'descriptor'), 'w')),
                (fd) =>
                    Effect.try({ try: () => fstatSync(fd), catch: Function.constVoid }).pipe(
                        Effect.map(() => closeSync(fd)),
                        Effect.ignore,
                    ),
            );
            const { service, activation, free, allocated } = yield* fixture({ 'demo.plist': { ...JOB, Sockets: { First: { SockPathName: '/fixture/first' }, Second: { SockPathName: '/fixture/second' } } } });
            activation.mockImplementation((name, listed, count) =>
                Option.liftPredicate(name, (entry) => entry === 'Second').pipe(
                    Option.match({
                        onSome: () => constants.errno.ESRCH,
                        onNone: () => {
                            assert.strictEqual(name, 'First');
                            assertInstanceOf(listed, BigUint64Array);
                            assertInstanceOf(count, BigUint64Array);
                            allocated.set(55n, Int32Array.of(descriptor));
                            listed.set([55n]);
                            count.set([1n]);
                            return 0;
                        },
                    }),
                ),
            );
            const job = yield* service;
            assert.deepStrictEqual(job.descriptors, Option.none());
            assert.deepStrictEqual(
                activation.mock.calls.map(([name]) => name),
                ['First', 'Second'],
            );
            assert.throws(() => {
                fstatSync(descriptor);
            }, /EBADF/v);
            assert.deepStrictEqual(free.mock.calls, [[55n]]);
        }),
    );
});
