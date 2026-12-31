import { constants, userInfo } from 'node:os';
import { basename, dirname, join } from 'node:path';
import process from 'node:process';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf, assertNone, assertSome } from '@effect/vitest/utils';
import { CoreFoundation } from '@rasm/darwin/core-foundation';
import { Ffi } from '@rasm/darwin/ffi';
import { Launchd } from '@rasm/darwin/launchd';
import { Processes } from '@rasm/darwin/processes';
import { DateTime, Duration, Effect, FileSystem, Layer, Option, Record, Stream } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const JOB = { Label: 'org.example.demo.agent', BundleProgram: 'Contents/MacOS/demo', ExitTimeOut: 17 };
const JOBS = { 'demo.plist': JOB };

const launchJob = Effect.fnUntraced(function* (jobs: (executable: string) => Record.ReadonlyRecord<string, Parameters<CoreFoundation['Service']['encodePropertyList']>[0]> = () => JOBS, watch: Processes['Service']['watch'] = () => Stream.empty) {
    const [{ encodePropertyList }, fs] = yield* Effect.all([CoreFoundation, FileSystem.FileSystem]);
    const bundle = join(yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath), 'Demo.app');
    const executable = join(bundle, JOB.BundleProgram);
    const agents = join(bundle, 'Contents', 'Library', 'LaunchAgents');
    yield* Effect.forEach([dirname(executable), agents], (folder) => fs.makeDirectory(folder, { recursive: true }));
    yield* fs.writeFileString(executable, '', { mode: 0o755 });
    const plists = { [join(bundle, 'Contents', 'Info.plist')]: { CFBundleIdentifier: 'org.example.demo', CFBundleShortVersionString: '3.7', CFBundleExecutable: basename(executable) }, ...Record.mapKeys(jobs(executable), (name) => join(agents, name)) };
    yield* Effect.forEach(Record.toEntries(plists), ([path, propertyList]) => Effect.flatMap(encodePropertyList(propertyList), (bytes) => fs.writeFile(path, bytes)));
    vi.spyOn(process, 'execPath', 'get').mockReturnValue(executable);
    return { bundle, executable, agents, launchd: yield* Launchd.make.pipe(Effect.provide(Layer.mock(Processes, { watch }))) };
});

const current = (jobs?: Parameters<typeof launchJob>[0]) =>
    launchJob(jobs).pipe(
        Effect.flatMap(({ launchd }) => launchd.current),
        Effect.flatMap(Effect.fromOption),
    );

const instance = (executable: string) => ({ pid: 700, instance: '0', started: DateTime.makeUnsafe(0), ppid: 1, pgid: 700, uid: 501, ruid: 501, rgid: 20, stat: 'SRUN' as const, comm: 'demo', executable: Option.some(executable) });

const activate =
    ({ ffi }: Ffi['Service'], sockets: Int32Array) =>
    (...[, descriptors, count]: Parameters<Ffi['Service']['functions']['launch_activate_socket']>) => {
        assertInstanceOf(descriptors, BigUint64Array);
        assertInstanceOf(count, BigUint64Array);
        descriptors.set([ffi.getRawPointer(sockets)]);
        count.set([BigInt(sockets.length)]);
        return 0;
    };

const descriptors = (open: ReturnType<Launchd['Service']['activate']>) =>
    Effect.map(open, (result) =>
        Option.map(result, (listeners) =>
            listeners.map(({ fd, transfer }) => {
                transfer();
                return fd;
            }),
        ),
    );

const activateSockets = (job: Option.Option.Value<Effect.Success<Launchd['Service']['current']>>) => Effect.map(Effect.all(Record.map(job.sockets, (socket) => descriptors(socket.activate))), Record.getSomes);

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.mergeAll(CoreFoundation.layer, Ffi.layer, nodeServices))('Launchd', (suite) => {
    suite.effect(
        'reads the enclosing bundle job that runs its executable',
        Effect.fnUntraced(function* () {
            const { functions } = yield* Ffi;
            vi.spyOn(functions, 'launch_activate_socket').mockReturnValue(constants.errno.ESRCH);
            const { executable, launchd } = yield* launchJob(() => ({
                'wrong.plist': { Label: 'wrong', Program: '/usr/local/bin/unrelated' },
                'matching.plist': { ...JOB, Sockets: { Web: { SockNodeName: '127.0.0.1', SockServiceName: '8765' }, Local: [{ SockPathName: '/var/run/first.sock' }, { SockPathName: '/var/run/second.sock' }] } },
            }));
            const job = yield* Effect.flatMap(launchd.current, Effect.fromOption);
            assert.include(job, { identifier: 'org.example.demo', version: '3.7', executable });
            assertSome(job.label, 'org.example.demo.agent');
            assertSome(job.exitTimeout, Duration.seconds(17));
            assert.deepStrictEqual(job.socketPaths, ['/var/run/first.sock', '/var/run/second.sock']);
            assertSome(
                Option.map(job.address, ({ host, port }) => ({ host: String(host), port })),
                { host: '127.0.0.1', port: 8765 },
            );
            assert.deepStrictEqual(yield* activateSockets(job), {});
        }),
    );

    suite.effect.each([
        { key: 'BundleProgram', launch: () => ({ BundleProgram: JOB.BundleProgram, Program: '/usr/local/bin/other' }), timeout: 17, expected: Option.some(Duration.seconds(17)) },
        { key: 'ProgramArguments', launch: (executable: string) => ({ ProgramArguments: [executable, '/usr/local/bin/other'] }), timeout: 0, expected: Option.none() },
    ])(
        'finds its job by $key and reads an exit timeout of $timeout seconds',
        Effect.fnUntraced(function* ({ launch, timeout, expected }) {
            const job = yield* current((executable) => ({ 'candidate.plist': { Label: 'org.example.candidate', ExitTimeOut: timeout, ...launch(executable) } }));
            assertSome(job.label, 'org.example.candidate');
            assert.deepStrictEqual(job.exitTimeout, expected);
        }),
    );

    suite.effect(
        'refuses two jobs running its executable',
        Effect.fnUntraced(function* () {
            const { executable, agents, launchd } = yield* launchJob((program) => ({ 'first.plist': JOB, 'second.plist': { Label: 'another', Program: program } }));
            const { reason } = yield* Effect.flip(launchd.current);
            assert.include(reason, { _tag: 'InvalidData', method: 'current', pathOrDescriptor: executable });
            assert.include(reason.message, `${agents}/first.plist and ${agents}/second.plist`);
        }),
    );

    suite.effect(
        'has no job when none runs its executable, and still lists those of the bundle',
        Effect.fnUntraced(function* () {
            const { bundle, agents, launchd } = yield* launchJob(() => ({ 'agent.plist': { Label: 'org.example.other', ProgramArguments: ['bin/other', '--serve'] }, 'tool.plist': { Label: 'org.example.tool', Program: 'tool' } }));
            assertNone(yield* launchd.current);
            const jobs = yield* launchd.jobs(bundle);
            assert.deepStrictEqual(
                jobs.map(({ plist, label, programs }) => [plist, Option.getOrUndefined(label), programs]),
                [
                    [join(agents, 'agent.plist'), 'org.example.other', ['/bin/other']],
                    [join(agents, 'tool.plist'), 'org.example.tool', ['/usr/bin/tool', '/bin/tool', '/usr/sbin/tool', '/sbin/tool']],
                ],
            );
        }),
    );

    suite.effect(
        'refuses a job that names no program',
        Effect.fnUntraced(function* () {
            const { bundle, agents, launchd } = yield* launchJob(() => ({ 'demo.plist': { Label: 'org.example.demo' } }));
            assert.include((yield* Effect.flip(launchd.jobs(bundle))).reason, { _tag: 'InvalidData', method: 'jobs', pathOrDescriptor: join(agents, 'demo.plist') });
        }),
    );

    suite.effect.each([
        { options: undefined, flags: '' },
        { options: { restart: true, domain: 'system' }, flags: '-k ' },
    ])(
        'starts a job with $options and answers once it runs its own program',
        Effect.fnUntraced(function* ({ options, flags }) {
            const fs = yield* FileSystem.FileSystem;
            const folder = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(join(folder, 'launchctl'), `#!/usr/bin/env bash\nprintf '%s' "$*" >"$0.arguments"\nprintf '700\\n'\n`, { mode: 0o755 });
            vi.stubEnv('PATH', `${folder}:${process.env['PATH']}`);
            const { launchd } = yield* launchJob(undefined, (pid) => (pid === 700 ? Stream.make(instance('/usr/libexec/xpcproxy'), instance('/usr/local/bin/demo')) : Stream.empty));
            const running = yield* launchd.start(JOB.Label, options);
            assertSome(running.executable, '/usr/local/bin/demo');
            assert.strictEqual(yield* fs.readFileString(join(folder, 'launchctl.arguments')), `kickstart ${flags}-p ${options?.domain ?? `gui/${userInfo().uid}`}/${JOB.Label}`);
        }),
    );

    suite.effect(
        'returns every activated descriptor and frees the list launchd allocated',
        Effect.fnUntraced(function* () {
            const [native, { launchd }] = yield* Effect.all([Ffi, launchJob()]);
            const listed = Int32Array.of(19, 27);
            vi.spyOn(native.functions, 'launch_activate_socket').mockImplementation(activate(native, listed));
            const freed = vi.spyOn(native.functions, 'free').mockReturnValue(undefined);
            assertSome(yield* descriptors(launchd.activate('Web')), [19, 27]);
            assert.deepStrictEqual(freed.mock.calls, [[native.ffi.getRawPointer(listed)]]);
        }),
    );

    suite.effect(
        'reports a refused activation as PermissionDenied',
        Effect.fnUntraced(function* () {
            const [{ functions }, { launchd }] = yield* Effect.all([Ffi, launchJob()]);
            vi.spyOn(functions, 'launch_activate_socket').mockReturnValue(constants.errno.EACCES);
            assert.include((yield* Effect.flip(launchd.activate('Web'))).reason, { _tag: 'PermissionDenied', method: 'activate', pathOrDescriptor: 'Web' });
        }),
    );

    suite.effect(
        'finds no socket in a process launchd does not run and refuses a name holding a NUL',
        Effect.fnUntraced(function* () {
            const { launchd } = yield* launchJob();
            assertNone(yield* launchd.activate('Local'));
            assert.strictEqual((yield* Effect.flip(launchd.activate('Local\0extra'))).reason._tag, 'BadArgument');
        }),
    );

    suite.effect(
        'holds the descriptors of each socket under its name, activating them once',
        Effect.fnUntraced(function* () {
            const native = yield* Ffi;
            vi.spyOn(native.functions, 'free').mockReturnValue(undefined);
            const called = vi.spyOn(native.functions, 'launch_activate_socket').mockImplementation((name, ...rest) => activate(native, name === 'Admin' ? Int32Array.of(19, 27) : Int32Array.of(31))(name, ...rest));
            const { launchd } = yield* launchJob(() => ({ 'demo.plist': { ...JOB, Sockets: { Admin: { SockServiceName: '81' }, Web: { SockServiceName: '80' } } } }));
            const first = yield* Effect.flatMap(launchd.current, Effect.fromOption);
            const second = yield* Effect.flatMap(launchd.current, Effect.fromOption);
            assert.deepStrictEqual(yield* activateSockets(first), { Admin: [19, 27], Web: [31] });
            assert.strictEqual(second, first);
            assert.strictEqual(called.mock.calls.length, 2);
        }),
    );

    suite.effect(
        'keeps the descriptors of a socket beside one launchd holds nothing for',
        Effect.fnUntraced(function* () {
            const native = yield* Ffi;
            vi.spyOn(native.functions, 'free').mockReturnValue(undefined);
            vi.spyOn(native.functions, 'launch_activate_socket').mockImplementation((name, ...rest) => (name === 'Second' ? activate(native, Int32Array.of(19))(name, ...rest) : constants.errno.ESRCH));
            const job = yield* current(() => ({ 'demo.plist': { ...JOB, Sockets: { First: { SockPathName: '/var/run/first' }, Second: { SockPathName: '/var/run/second' } } } }));
            assert.deepStrictEqual(yield* activateSockets(job), { Second: [19] });
        }),
    );
});
