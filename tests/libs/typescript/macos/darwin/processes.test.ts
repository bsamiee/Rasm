import { Buffer } from 'node:buffer';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Notifications } from '@rasm/darwin/notifications';
import { Processes } from '@rasm/darwin/processes';
import { sdk } from '@rasm/darwin/sdk';
import { ByteSize, DateTime, Duration, Effect, Layer, Option, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PID = 700;
const IDENTITY = { pid: PID, started: DateTime.makeUnsafe('1970-01-01T00:01:40.123Z') };
const { PROC_PIDTASKINFO, PROC_PIDLISTFDS, PROC_PIDVNODEPATHINFO, RUSAGE_INFO_V6 } = sdk.constants;
const { kinfo_proc, proc_taskinfo, proc_fdinfo, proc_vnodepathinfo, rusage_info_v6 } = sdk.structs;

// --- [OPERATIONS] ----------------------------------------------------------------------

const inspecting = Effect.fnUntraced(function* ({ seconds = 100n, invocation = Buffer.alloc(0) }: { readonly seconds?: bigint; readonly invocation?: Buffer } = {}) {
    const { functions } = yield* Ffi;
    const { fields } = kinfo_proc;
    const record = Buffer.alloc(kinfo_proc.size);
    record.writeBigInt64LE(seconds, fields['kp_proc.p_starttime.tv_sec'].offset);
    record.writeInt32LE(123_456, fields['kp_proc.p_starttime.tv_usec'].offset);
    record.writeInt8(2, fields['kp_proc.p_stat'].offset);
    record.writeInt32LE(42, fields['kp_eproc.e_ppid'].offset);
    record.writeInt32LE(76, fields['kp_eproc.e_pgid'].offset);
    record.writeUInt32LE(510, fields['kp_eproc.e_ucred.cr_uid'].offset);
    record.writeUInt32LE(511, fields['kp_eproc.e_pcred.p_ruid'].offset);
    record.writeUInt32LE(18, fields['kp_eproc.e_pcred.p_rgid'].offset);
    record.write('café\0', fields['kp_proc.p_comm'].offset);
    const answers: Record.ReadonlyRecord<string, Buffer> = { [`1.14.1.${PID}`]: record, [`1.14.1.${PID + 1}`]: record, [`1.49.${PID}`]: invocation };
    vi.spyOn(functions, 'sysctl').mockImplementation((mib, size, output, length) => {
        assertInstanceOf(mib, Int32Array);
        assertInstanceOf(length, BigUint64Array);
        const target = output ?? Buffer.alloc(0);
        assertInstanceOf(target, Buffer);
        const answer = Option.getOrElse(Record.get(answers, mib.subarray(0, size).join('.')), () => Buffer.alloc(0));
        length.set([BigInt(answer.length)]);
        answer.copy(target);
        return 0;
    });
    vi.spyOn(functions, 'mach_timebase_info').mockImplementation((timebase) => {
        assertInstanceOf(timebase, Uint32Array);
        timebase.set([3, 2]);
        return 0;
    });
    vi.spyOn(functions, 'proc_pidpath').mockImplementation((_pid, path) => {
        assertInstanceOf(path, Buffer);
        return path.write('/usr/local/bin/demo');
    });
    return { functions, processes: yield* Processes.make };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.mergeAll(Layer.effect(CoreFoundation, CoreFoundation.make), Layer.mock(Notifications, {})).pipe(Layer.provideMerge(Layer.effect(Ffi, Ffi.make))))('Processes', (suite) => {
    suite.effect(
        'decodes a kernel process record with its start cut to milliseconds',
        Effect.fnUntraced(function* () {
            const { processes } = yield* inspecting();
            assert.deepStrictEqual(yield* processes.instance(PID), { ...IDENTITY, ppid: 42, pgid: 76, uid: 510, ruid: 511, rgid: 18, stat: 'SRUN', comm: 'café', executable: Option.some('/usr/local/bin/demo') });
        }),
    );

    suite.effect(
        'reports a process the kernel does not know as NotFound',
        Effect.fnUntraced(function* () {
            const { processes } = yield* inspecting();
            assert.include((yield* Effect.flip(processes.instance(999))).reason, { _tag: 'NotFound', method: 'instance', pathOrDescriptor: 999 });
        }),
    );

    suite.effect(
        'lists processes past a filled buffer without those that exited',
        Effect.fnUntraced(function* () {
            const { functions, processes } = yield* inspecting();
            const running = [PID, ...Array.from({ length: 63 }, (_, index) => 1000 + index), PID + 1];
            vi.spyOn(functions, 'proc_listallpids').mockImplementation((output, bytes) => {
                const pids = output ?? new Int32Array(1);
                assertInstanceOf(pids, Int32Array);
                const listed = running.slice(0, bytes === 0 ? 1 : bytes / Int32Array.BYTES_PER_ELEMENT);
                pids.set(listed);
                return listed.length;
            });
            assert.deepStrictEqual(
                (yield* processes.list).map(({ pid }) => pid),
                [PID, PID + 1],
            );
        }),
    );

    suite.effect(
        'splits a process argument area into its executable, arguments, and first value of each variable',
        Effect.fnUntraced(function* () {
            const { processes } = yield* inspecting({ invocation: Buffer.concat([Buffer.from('020000002f62696e2f780000', 'hex'), Buffer.from('demo\0\0APP_ENV=hello=world\0MODE=first\0MODE=second\0\0')]) });
            assert.deepStrictEqual(yield* processes.invocation(IDENTITY), { executable: '/bin/x', arguments: ['demo', ''], environment: Option.some({ APP_ENV: 'hello=world', MODE: 'first' }) });
        }),
    );

    suite.effect(
        'reads no environment when the kernel leaves it unterminated',
        Effect.fnUntraced(function* () {
            const { processes } = yield* inspecting({ invocation: Buffer.concat([Buffer.from('010000002f62696e2f780000', 'hex'), Buffer.from('demo\0ONLY=one\0')]) });
            assert.deepStrictEqual(yield* processes.invocation(IDENTITY), { executable: '/bin/x', arguments: ['demo'], environment: Option.none() });
        }),
    );

    suite.effect(
        'refuses an argument area holding fewer strings than it counts',
        Effect.fnUntraced(function* () {
            const { processes } = yield* inspecting({ invocation: Buffer.concat([Buffer.from('030000002f62696e2f780000', 'hex'), Buffer.from('demo\0')]) });
            assert.include((yield* Effect.flip(processes.invocation(IDENTITY))).reason, { _tag: 'InvalidData', method: 'invocation', pathOrDescriptor: PID });
        }),
    );

    suite.effect.each([
        { name: 'returns the working directory of the process it was given', seconds: 100n, outcome: '/tmp/work' },
        { name: 'refuses the working directory of a process that reused its identifier', seconds: 102n, outcome: 'NotFound' },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ seconds, outcome }) {
            const { functions, processes } = yield* inspecting({ seconds });
            vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor, _argument, info, size) => {
                assert.strictEqual(flavor, PROC_PIDVNODEPATHINFO);
                assertInstanceOf(info, Buffer);
                info.write('/tmp/work\0', proc_vnodepathinfo.fields['pvi_cdir.vip_path'].offset);
                return size;
            });
            assert.strictEqual(yield* Effect.match(processes.workingDirectory(IDENTITY), { onSuccess: (path): string => path, onFailure: ({ reason }) => reason._tag }), outcome);
        }),
    );

    suite.effect(
        'refuses a task record the kernel wrote short',
        Effect.fnUntraced(function* () {
            const { functions, processes } = yield* inspecting();
            vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor) => {
                assert.strictEqual(flavor, PROC_PIDTASKINFO);
                return proc_taskinfo.size - 1;
            });
            assert.include((yield* Effect.flip(processes.taskInfo(IDENTITY))).reason, { _tag: 'InvalidData', method: 'taskInfo', pathOrDescriptor: PID });
        }),
    );

    suite.effect(
        'counts descriptors past a filled buffer',
        Effect.fnUntraced(function* () {
            const { functions, processes } = yield* inspecting();
            vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor, _argument, listed, size) => {
                assert.strictEqual(flavor, PROC_PIDLISTFDS);
                return listed === null ? 3 * proc_fdinfo.size : Math.min(27 * proc_fdinfo.size, size);
            });
            assert.strictEqual(yield* processes.descriptors(IDENTITY), 27);
        }),
    );

    suite.effect(
        'names every known bit and value of signing information and keeps the unknown bits',
        Effect.fnUntraced(function* () {
            const [cf, stack, { functions, processes }] = yield* Effect.all([CoreFoundation, Ffi.scopedStack, inspecting()]);
            const code = yield* Effect.fromResult(cf.createValue('static code', stack));
            const information = yield* Effect.fromResult(cf.createValue({ identifier: 'org.example.demo', flags: 6, status: 3, 'digest-algorithm': 2, 'digest-algorithms': [1, 4] }, stack));
            vi.spyOn(functions, 'SecStaticCodeCreateWithPath').mockImplementation((_url, _flags, result) => {
                assertInstanceOf(result, BigUint64Array);
                result.set([functions.CFRetain(code)]);
                return 0;
            });
            const copied = vi.spyOn(functions, 'SecCodeCopySigningInformation').mockImplementation((_code, _flags, result) => {
                assertInstanceOf(result, BigUint64Array);
                result.set([functions.CFRetain(information)]);
                return 0;
            });
            assert.deepStrictEqual<unknown>(yield* processes.signingInformation('/usr/local/bin/demo', ['kSecCSSigningInformation', 'kSecCSRequirementInformation']), {
                kSecCodeInfoIdentifier: 'org.example.demo',
                kSecCodeInfoFlags: ['kSecCodeSignatureAdhoc', 4],
                kSecCodeInfoStatus: ['CS_VALID', 'CS_ADHOC'],
                kSecCodeInfoDigestAlgorithm: 'kSecCodeSignatureHashSHA256',
                kSecCodeInfoDigestAlgorithms: ['kSecCodeSignatureHashSHA1', 'kSecCodeSignatureHashSHA384'],
            });
            assert.deepStrictEqual(
                copied.mock.calls.map(([held, flags]) => [held, flags]),
                [[code, 6]],
            );
        }),
    );

    suite.effect(
        'converts resource usage from host ticks and keeps the unknown flag bits',
        Effect.fnUntraced(function* () {
            const { functions, processes } = yield* inspecting();
            vi.spyOn(functions, 'proc_pid_rusage').mockImplementation((_pid, flavor, usage) => {
                assert.strictEqual(flavor, RUSAGE_INFO_V6);
                assertInstanceOf(usage, Buffer);
                usage.writeBigUInt64LE(8n, rusage_info_v6.units.mach_absolute_time.ri_user_time.offset);
                usage.writeBigUInt64LE(123_456_789n, rusage_info_v6.units.bytes.ri_resident_size.offset);
                usage.writeBigUInt64LE(23n, rusage_info_v6.fields.ri_pageins.offset);
                usage.writeBigUInt64LE(5n, rusage_info_v6.fields.ri_flags.offset);
                return 0;
            });
            const { ri_user_time, ri_resident_size, ri_pageins, ri_flags } = yield* processes.resourceUsage(IDENTITY);
            assert.deepStrictEqual({ ri_user_time, ri_resident_size, ri_pageins, ri_flags }, { ri_user_time: Duration.nanos(12n), ri_resident_size: ByteSize.bytes(123_456_789n), ri_pageins: 23n, ri_flags: ['RU_PROC_RUNS_RESLIDE', 4n] });
        }),
    );
});
