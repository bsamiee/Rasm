import { Buffer } from 'node:buffer';
import { assert, describe, expect, it, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Processes } from '@rasm/darwin/processes';
import { sdk } from '@rasm/darwin/sdk';
import { ByteSize, DateTime, Duration, Effect, Function, Option } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PID = 700;
const START = DateTime.makeUnsafe('1970-01-01T00:01:40.123Z');
const IDENTITY = { pid: PID, started: START };
const { CTL_KERN, KERN_PROC, KERN_PROC_PID, KERN_PROCARGS2, PROC_PIDTASKINFO, PROC_PIDLISTFDS, PROC_PIDVNODEPATHINFO, RUSAGE_INFO_V6 } = sdk.constants;
const { kinfo_proc, proc_taskinfo, proc_fdinfo, proc_vnodepathinfo, rusage_info_v6 } = sdk.structs;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fixture = Effect.fnUntraced(function* (options: { readonly invocation?: Buffer; readonly start?: bigint; readonly list?: readonly number[] } = {}) {
    const native = yield* Ffi.make;
    const { functions } = native;
    const record = Buffer.alloc(kinfo_proc.size);
    const { fields } = kinfo_proc;
    record.writeBigInt64LE(options.start ?? 100n, fields['kp_proc.p_starttime.tv_sec'].offset);
    record.writeInt32LE(123_456, fields['kp_proc.p_starttime.tv_usec'].offset);
    record.writeInt8(2, fields['kp_proc.p_stat'].offset);
    record.writeInt32LE(42, fields['kp_eproc.e_ppid'].offset);
    record.writeInt32LE(76, fields['kp_eproc.e_pgid'].offset);
    record.writeUInt32LE(510, fields['kp_eproc.e_ucred.cr_uid'].offset);
    record.writeUInt32LE(511, fields['kp_eproc.e_pcred.p_ruid'].offset);
    record.writeUInt32LE(18, fields['kp_eproc.e_pcred.p_rgid'].offset);
    record.write('café\0', fields['kp_proc.p_comm'].offset);
    const cf = yield* CoreFoundation.make.pipe(Effect.provideService(Ffi, native));
    vi.spyOn(functions, 'mach_timebase_info').mockImplementation((target) => {
        assertInstanceOf(target, Uint32Array);
        target.set([3, 2]);
        return 0;
    });
    vi.spyOn(functions, 'sysctl').mockImplementation((mib, size, output, length) => {
        assertInstanceOf(mib, Int32Array);
        assertInstanceOf(length, BigUint64Array);
        const pid = mib[size - 1];
        const process = pid === PID || pid === PID + 1 ? record : undefined;
        const data = mib[1] === KERN_PROCARGS2 ? options.invocation : process;
        assert.deepStrictEqual([...mib], mib[1] === KERN_PROCARGS2 ? [CTL_KERN, KERN_PROCARGS2, PID] : [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]);
        length.set([BigInt(data?.byteLength ?? 0)]);
        Option.all([Option.fromNullishOr(output), Option.fromUndefinedOr(data)]).pipe(
            Option.match({
                onNone: Function.constVoid,
                onSome: ([target, bytes]) => {
                    assertInstanceOf(target, Buffer);
                    bytes.copy(target);
                },
            }),
        );
        return 0;
    });
    vi.spyOn(functions, 'proc_pidpath').mockImplementation((_pid, output) => {
        assertInstanceOf(output, Buffer);
        return output.write('/fixture/bin/demo');
    });
    const list = options.list ?? [PID];
    vi.spyOn(functions, 'proc_listallpids').mockImplementation((output, bytes) =>
        Option.match(Option.fromNullishOr(output), {
            onNone: () => 1,
            onSome: (target) => {
                assertInstanceOf(target, Int32Array);
                const pids = list.slice(0, bytes / Int32Array.BYTES_PER_ELEMENT);
                target.set(pids);
                return pids.length;
            },
        }),
    );
    const service = yield* Processes.make.pipe(Effect.provideService(Ffi, { ...native, ffi: { ...native.ffi, getUint32: () => 1 }, symbols: { ...native.symbols, mach_task_self_: () => 1n } }), Effect.provideService(CoreFoundation, cf));
    return { service, functions, cf };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Darwin processes', () => {
    it.live('decodes a kernel process record, including fractional start time and distinct identities', () =>
        Effect.gen(function* () {
            const { service } = yield* fixture();
            assert.deepStrictEqual(yield* service.instance(PID), {
                ...IDENTITY,
                ppid: 42,
                pgid: 76,
                uid: 510,
                ruid: 511,
                rgid: 18,
                stat: 'SRUN',
                comm: 'café',
                executable: Option.some('/fixture/bin/demo'),
            });
        }),
    );

    it.live('retries a saturated PID buffer and excludes records for exited processes', () =>
        Effect.gen(function* () {
            const { service } = yield* fixture({ list: [PID, ...Array.from({ length: 63 }, (_, index) => 1000 + index), PID + 1] });
            const listed = yield* service.list;
            assert.deepStrictEqual(
                listed.map(({ pid }) => pid),
                [PID, PID + 1],
            );
        }),
    );

    it.live('reports a missing process rather than returning a zeroed record', () =>
        Effect.gen(function* () {
            const { service } = yield* fixture();
            const error = yield* Effect.flip(service.instance(999));
            assert.include(error.reason, { _tag: 'NotFound', method: 'instance', pathOrDescriptor: 999 });
        }),
    );

    it.live('extracts arguments and environment from aligned kernel bytes without treating an empty argument as an environment terminator', () =>
        Effect.gen(function* () {
            const invocation = Buffer.concat([Buffer.from('020000002f62696e2f780000', 'hex'), Buffer.from('demo\0\0FIXTURE=hello=world\0MODE=two\0\0')]);
            const { service } = yield* fixture({ invocation });
            assert.deepStrictEqual(yield* service.invocation(IDENTITY), { arguments: ['demo', ''], environment: Option.some({ FIXTURE: 'hello=world', MODE: 'two' }) });
        }),
    );

    it.live('rejects an argument record whose declared argument count exceeds its terminated strings', () =>
        Effect.gen(function* () {
            const invocation = Buffer.concat([Buffer.from('030000002f62696e2f780000', 'hex'), Buffer.from('demo\0')]);
            const { service } = yield* fixture({ invocation });
            const failure = yield* Effect.flip(service.invocation(IDENTITY));
            assert.include(failure.reason, { _tag: 'InvalidData', method: 'invocation', pathOrDescriptor: PID });
        }),
    );

    it.live('does not attribute a working directory to a mismatched process identity', () =>
        Effect.gen(function* () {
            const { service, functions } = yield* fixture({ start: 102n });
            vi.spyOn(functions, 'proc_pidinfo').mockImplementation((pid, flavor, _argument, output, size) => {
                assert.strictEqual(pid, PID);
                assert.strictEqual(flavor, PROC_PIDVNODEPATHINFO);
                assertInstanceOf(output, Buffer);
                output.write('/fixture/work\0', proc_vnodepathinfo.fields['pvi_cdir.vip_path'].offset);
                return size;
            });
            const failure = yield* Effect.flip(service.workingDirectory(IDENTITY));
            assert.include(failure.reason, { _tag: 'NotFound', method: 'workingDirectory', pathOrDescriptor: PID });
        }),
    );

    it.live('rejects a short process task record instead of interpreting its zero padding', () =>
        Effect.gen(function* () {
            const { service, functions } = yield* fixture();
            vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor) => {
                assert.strictEqual(flavor, PROC_PIDTASKINFO);
                return proc_taskinfo.size - 1;
            });
            const failure = yield* Effect.flip(service.taskInfo(IDENTITY));
            assert.include(failure.reason, { _tag: 'InvalidData', method: 'taskInfo', pathOrDescriptor: PID });
        }),
    );

    it.live('decodes task thread count and virtual size, including sizes beyond a 32-bit integer', () =>
        Effect.gen(function* () {
            const { service, functions } = yield* fixture();
            vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor, _argument, output, size) => {
                assert.strictEqual(flavor, PROC_PIDTASKINFO);
                assertInstanceOf(output, Buffer);
                output.writeInt32LE(11, proc_taskinfo.fields.pti_threadnum.offset);
                output.writeBigUInt64LE(9_000_000_001n, proc_taskinfo.units.bytes.pti_virtual_size.offset);
                return size;
            });
            const info = yield* service.taskInfo(IDENTITY);
            assert.strictEqual(info.pti_threadnum, 11);
            assert.strictEqual(ByteSize.toBigInt(info.pti_virtual_size), 9_000_000_001n);
        }),
    );

    it.live('retries a filled descriptor buffer and returns descriptor count rather than bytes', () =>
        Effect.gen(function* () {
            const { service, functions } = yield* fixture();
            vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor, _argument, output, size) => {
                assert.strictEqual(flavor, PROC_PIDLISTFDS);
                return output === null ? 3 * proc_fdinfo.size : Math.min(27 * proc_fdinfo.size, size);
            });
            assert.strictEqual(yield* service.descriptors(IDENTITY), 27);
        }),
    );

    it.live('maps signing dictionary fields and preserves unnamed bit flags', () =>
        Effect.gen(function* () {
            const { service, functions, cf } = yield* fixture();
            using stack = new DisposableStack();
            const code = yield* Effect.fromResult(cf.createValue('synthetic code reference', stack));
            const metadata = yield* Effect.fromResult(
                cf.createValue(
                    {
                        identifier: 'org.example.fixture',
                        flags: 6,
                        status: 3,
                        'digest-algorithm': 2,
                        'digest-algorithms': [1, 4],
                    },
                    stack,
                ),
            );
            vi.spyOn(functions, 'SecStaticCodeCreateWithPath').mockImplementation((_url, _flags, result) => {
                assertInstanceOf(result, BigUint64Array);
                result.set([functions.CFRetain(code)]);
                return 0;
            });
            vi.spyOn(functions, 'SecCodeCopySigningInformation').mockImplementation((held, flags, result) => {
                assert.strictEqual(held, code);
                assert.strictEqual(flags, 6);
                assertInstanceOf(result, BigUint64Array);
                result.set([functions.CFRetain(metadata)]);
                return 0;
            });
            const info = yield* service.signingInformation('/fixture/bin/demo', ['kSecCSSigningInformation', 'kSecCSRequirementInformation']);

            expect(info).toStrictEqual({
                kSecCodeInfoIdentifier: 'org.example.fixture',
                kSecCodeInfoFlags: ['kSecCodeSignatureAdhoc', 4],
                kSecCodeInfoStatus: ['CS_VALID', 'CS_ADHOC'],
                kSecCodeInfoDigestAlgorithm: 'kSecCodeSignatureHashSHA256',
                kSecCodeInfoDigestAlgorithms: ['kSecCodeSignatureHashSHA1', 'kSecCodeSignatureHashSHA384'],
            });
        }),
    );

    it.live('converts resource ticks using the host timebase, retains unknown flags, and separates byte counts from event counts', () =>
        Effect.gen(function* () {
            const { service, functions } = yield* fixture();
            vi.spyOn(functions, 'proc_pid_rusage').mockImplementation((pid, flavor, output) => {
                assert.strictEqual(pid, PID);
                assert.strictEqual(flavor, RUSAGE_INFO_V6);
                assertInstanceOf(output, Buffer);
                output.writeBigUInt64LE(8n, rusage_info_v6.units.mach_absolute_time.ri_user_time.offset);
                output.writeBigUInt64LE(123_456_789n, rusage_info_v6.units.bytes.ri_resident_size.offset);
                output.writeBigUInt64LE(23n, rusage_info_v6.fields.ri_pageins.offset);
                output.writeBigUInt64LE(5n, rusage_info_v6.fields.ri_flags.offset);
                return 0;
            });
            const usage = yield* service.resourceUsage(IDENTITY);
            assert.deepStrictEqual(usage.ri_user_time, Duration.nanos(12n));
            assert.strictEqual(ByteSize.toBigInt(usage.ri_resident_size), 123_456_789n);
            assert.strictEqual(usage.ri_pageins, 23n);
            assert.deepStrictEqual(usage.ri_flags, ['RU_PROC_RUNS_RESLIDE', 4n]);
        }),
    );
});
