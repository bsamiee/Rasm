import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import { Array, ByteSize, Context, Data, DateTime, Duration, Effect, Equal, flow, Layer, Match, Option, PlatformError, Predicate, Record, Result, Schema, UndefinedOr } from 'effect';
import { CoreFoundation } from '#/core-foundation';
import { type Call, DarwinFfi, decoder, enumerator, flags, mask, scopedStack, text } from '#/ffi';
import sdk from '#/sdk.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type Validity<Target> = keyof typeof sdk.enumerations.SecCSFlags | (Target extends string ? keyof typeof sdk.enumerations.SecStaticCodeCheckValidity : never);

// --- [MODELS] --------------------------------------------------------------------------

class ProcessInstance extends Data.Class<{
    readonly pid: number;
    readonly started: DateTime.Utc;
    readonly ppid: number;
    readonly pgid: number;
    readonly uid: number;
    readonly ruid: number;
    readonly rgid: number;
    readonly stat: keyof typeof sdk.enumerations.p_stat;
    readonly comm: string;
    readonly executable: Option.Option<string>;
}> {}
const SigningNumbers = Schema.Struct({
    kSecCodeInfoFlags: Schema.optional(Schema.Int),
    kSecCodeInfoStatus: Schema.optional(Schema.Int),
    kSecCodeInfoDigestAlgorithm: Schema.optional(Schema.Int),
    kSecCodeInfoDigestAlgorithms: Schema.Int.pipe(Schema.Array, Schema.optional),
});

// --- [SERVICES] ------------------------------------------------------------------------

class Processes extends Context.Service<Processes>()('@rasm/darwin/processes', {
    make: Effect.gen(function* () {
        const [{ ffi, lib, native, errno, refused, machRefused }, cf] = yield* Effect.all([DarwinFfi, CoreFoundation]);
        const { CTL_KERN, KERN_ARGMAX, KERN_PROC, KERN_PROC_PID, KERN_PROCARGS2, PROC_PIDVNODEPATHINFO, PROC_PIDARCHINFO, PROC_PIDPATHINFO_MAXSIZE, RUSAGE_INFO_V6, TASK_AUDIT_TOKEN, TASK_AUDIT_TOKEN_COUNT, errSecSuccess } = sdk.constants;
        const { kinfo_proc: kinfo, proc_vnodepathinfo: vnodepathinfo, proc_archinfo: archinfo, rusage_info_v6: rusage } = sdk.structs;
        const { p_stat, ri_flags: usageFlags, SecCodeCopySigningInformation: informationFlags, SecCSFlags, SecStaticCodeCheckValidity, SecCodeSignatureFlags, kSecCodeInfoStatus, SecCSDigestAlgorithm } = sdk.enumerations;
        const decodeKinfo = decoder(kinfo.fields);
        const decodeArchitecture = decoder(archinfo.fields);
        const decodeUsage = decoder(rusage.fields);
        const decodeTicks = decoder(rusage.units.mach_absolute_time);
        const decodeBytes = decoder(rusage.units.bytes);
        const call = (method: string, syscall: string, pathOrDescriptor: number | string): Call => ({ module: Processes.key, method, syscall, pathOrDescriptor });
        const task = ffi.getUint32(lib.getSymbol('mach_task_self_'));
        const timebase = new Uint32Array(2);
        const timed = native.mach_timebase_info(timebase);
        const [numer = 0, denom = 0] = timebase;
        yield* Effect.when(machRefused(call('make', 'mach_timebase_info', 'mach_timebase_info'), timed), Effect.succeed(timed !== 0));
        const limit = new Int32Array(1);
        yield* Effect.when(
            refused(call('make', 'sysctl', 'kern.argmax')),
            Effect.sync(() => native.sysctl(Int32Array.of(CTL_KERN, KERN_ARGMAX), 2, limit, BigUint64Array.of(BigInt(limit.byteLength)), null, 0n) !== 0),
        );
        const [argmax = 0] = limit;
        const started = (values: ReturnType<typeof decodeKinfo>) => DateTime.makeUnsafe(Number(values['kp_proc.p_starttime.tv_sec']) * 1000 + Math.trunc(Number(values['kp_proc.p_starttime.tv_usec']) / 1000));
        const kernel = (pid: number) =>
            Effect.suspend(() => {
                const record = Buffer.alloc(kinfo.size);
                const length = BigUint64Array.of(BigInt(record.byteLength));
                return native.sysctl(Int32Array.of(CTL_KERN, KERN_PROC, KERN_PROC_PID, pid), 4, record, length, null, 0n) === 0 ? Effect.succeed(length[0] === 0n ? Option.none<Buffer>() : Option.some(record)) : refused(call('kernel', 'sysctl', pid));
            });
        const verify = Effect.fnUntraced(function* (process: ProcessInstance, method: string) {
            const current = yield* kernel(process.pid);
            return Option.exists(current, (record) => Equal.equals(started(decodeKinfo(record)), process.started))
                ? undefined
                : yield* PlatformError.systemError({ _tag: 'NotFound', ...call(method, 'sysctl', process.pid), description: `process ${process.pid} started ${DateTime.formatIso(process.started)} has exited` });
        });
        const instance = Effect.fnUntraced(function* (pid: number) {
            const record = yield* Option.match(yield* kernel(pid), {
                onNone: () => PlatformError.systemError({ _tag: 'NotFound', ...call('instance', 'sysctl', pid), description: `no process ${pid}` }),
                onSome: Effect.succeed,
            });
            const path = Buffer.alloc(PROC_PIDPATHINFO_MAXSIZE);
            const length = native.proc_pidpath(pid, path, path.length);
            const executable = yield* Match.value(length > 0 ? 0 : errno()).pipe(
                Match.when(0, () => Effect.succeedSome(path.toString('utf-8', 0, length))),
                Match.whenOr(constants.errno.ENOENT, constants.errno.ESRCH, () => Effect.succeedNone),
                Match.orElse((code) => refused(call('instance', 'proc_pidpath', pid), code)),
            );
            const values = Record.map(decodeKinfo(record), Number);
            const found = new ProcessInstance({
                pid,
                started: started(values),
                ppid: values['kp_eproc.e_ppid'],
                pgid: values['kp_eproc.e_pgid'],
                uid: values['kp_eproc.e_ucred.cr_uid'],
                ruid: values['kp_eproc.e_pcred.p_ruid'],
                rgid: values['kp_eproc.e_pcred.p_rgid'],
                stat: yield* enumerator(p_stat, values['kp_proc.p_stat'], call('instance', 'sysctl', pid)),
                comm: text(record, kinfo.text['kp_proc.p_comm']),
                executable,
            });
            yield* verify(found, 'instance');
            return found;
        });
        const list = Effect.suspend(() => {
            const capacity = native.proc_listallpids(null, 0);
            const pids = new Int32Array(Math.max(capacity, 0));
            const listed = capacity < 0 ? capacity : native.proc_listallpids(pids, pids.byteLength);
            return listed < 0
                ? refused(call('list', 'proc_listallpids', 'all'))
                : Effect.filterMapEffect(
                      pids.subarray(0, listed),
                      flow(
                          instance,
                          Effect.map(Result.succeed),
                          Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                      ),
                  );
        });
        const code = Effect.fnUntraced(function* (target: string | ProcessInstance) {
            const owned = yield* scopedStack;
            using stack = new DisposableStack();
            const held = new BigUint64Array(1);
            if (Predicate.isString(target)) {
                const representation = Buffer.from(target);
                const url = stack.adopt(native.CFURLCreateFromFileSystemRepresentation(null, representation, representation.byteLength, 0), native.CFRelease);
                const status = native.SecStaticCodeCreateWithPath(url, 0, held);
                if (status !== errSecSuccess) {
                    return yield* cf.securityRefused(call('code', 'SecStaticCodeCreateWithPath', target), status);
                }
            } else {
                const name = new Uint32Array(1);
                const named = native.task_name_for_pid(task, target.pid, name);
                if (named !== 0) {
                    return yield* machRefused(call('code', 'task_name_for_pid', target.pid), named);
                }
                const port = stack.adopt(name[0] ?? 0, (right) => {
                    native.mach_port_deallocate(task, right);
                });
                const token = new Uint32Array(TASK_AUDIT_TOKEN_COUNT);
                const tokened = native.task_info(port, TASK_AUDIT_TOKEN, token, Uint32Array.of(TASK_AUDIT_TOKEN_COUNT));
                if (tokened !== 0) {
                    return yield* machRefused(call('code', 'task_info', target.pid), tokened);
                }
                const status = native.SecCodeCopyGuestWithAttributes(null, cf.createValue({ [sdk.strings.SecCodeCopyGuestWithAttributes.kSecGuestAttributeAudit]: new Uint8Array(token.buffer) }, stack), 0, held);
                if (status !== errSecSuccess) {
                    return yield* cf.securityRefused(call('code', 'SecCodeCopyGuestWithAttributes', target.pid), status);
                }
                yield* verify(target, 'code');
            }
            return owned.adopt(held[0] ?? 0n, native.CFRelease);
        });
        return {
            list,
            instance,
            arguments: Effect.fnUntraced(function* (process: ProcessInstance) {
                const area = Buffer.alloc(argmax);
                const length = BigUint64Array.of(BigInt(area.byteLength));
                if (native.sysctl(Int32Array.of(CTL_KERN, KERN_PROCARGS2, process.pid), 3, area, length, null, 0n) !== 0) {
                    return yield* refused(call('arguments', 'sysctl', process.pid));
                }
                yield* verify(process, 'arguments');
                const filled = area.subarray(0, Number(length[0] ?? 0n));
                const count = filled.readInt32LE(0);
                const path = filled.indexOf(0, Int32Array.BYTES_PER_ELEMENT) - Int32Array.BYTES_PER_ELEMENT;
                const strings = filled
                    .toString('utf-8', Int32Array.BYTES_PER_ELEMENT + (Math.trunc(path / BigUint64Array.BYTES_PER_ELEMENT) + 1) * BigUint64Array.BYTES_PER_ELEMENT)
                    .split('\0')
                    .slice(0, -1);
                const variables = strings.slice(count);
                const end = variables.indexOf('');
                const assignments = Array.filterMap(variables.slice(0, end).toReversed(), (variable) => {
                    const equals = variable.indexOf('=');
                    return equals === -1 ? Result.failVoid : Result.succeed([variable.slice(0, equals), variable.slice(equals + 1)] as const);
                });
                return { arguments: strings.slice(0, count), environment: end === -1 ? Option.none() : Option.some(Record.fromEntries(assignments)) };
            }),
            workingDirectory: Effect.fnUntraced(function* (process: ProcessInstance) {
                const info = Buffer.alloc(vnodepathinfo.size);
                if (native.proc_pidinfo(process.pid, PROC_PIDVNODEPATHINFO, 0n, info, info.length) !== info.length) {
                    return yield* refused(call('workingDirectory', 'proc_pidinfo', process.pid));
                }
                yield* verify(process, 'workingDirectory');
                return text(info, vnodepathinfo.text['pvi_cdir.vip_path']);
            }),
            architecture: Effect.fnUntraced(function* (process: ProcessInstance) {
                const info = Buffer.alloc(archinfo.size);
                if (native.proc_pidinfo(process.pid, PROC_PIDARCHINFO, 0n, info, info.length) !== info.length) {
                    return yield* refused(call('architecture', 'proc_pidinfo', process.pid));
                }
                yield* verify(process, 'architecture');
                const { p_cputype: type, p_cpusubtype: subtype } = Record.map(decodeArchitecture(info), Number);
                const name = ffi.toString(native.macho_arch_name_for_cpu_type(type, subtype));
                return name ?? (yield* PlatformError.systemError({ _tag: 'InvalidData', ...call('architecture', 'macho_arch_name_for_cpu_type', process.pid), description: `cpu type ${type} subtype ${subtype} names no architecture` }));
            }),
            resourceUsage: Effect.fnUntraced(function* (process: ProcessInstance) {
                const usage = Buffer.alloc(rusage.size);
                if (native.proc_pid_rusage(process.pid, RUSAGE_INFO_V6, usage) !== 0) {
                    return yield* refused(call('resourceUsage', 'proc_pid_rusage', process.pid));
                }
                yield* verify(process, 'resourceUsage');
                const { ri_flags: bits, ...counts } = decodeUsage(usage);
                return {
                    ...Record.map(counts, BigInt),
                    ri_flags: flags(usageFlags, Number(bits)),
                    ...Record.map(decodeTicks(usage), (ticks) => Duration.nanos((BigInt(ticks) * BigInt(numer)) / BigInt(denom))),
                    ...Record.map(decodeBytes(usage), ByteSize.bytes),
                };
            }),
            signingInformation: Effect.fnUntraced(function* (target: string | ProcessInstance, kinds: readonly (keyof typeof informationFlags | keyof typeof SecCSFlags)[]) {
                const owned = yield* scopedStack;
                const copied = new BigUint64Array(1);
                const called = call('signingInformation', 'SecCodeCopySigningInformation', subject(target));
                const status = native.SecCodeCopySigningInformation(yield* code(target), mask({ ...informationFlags, ...SecCSFlags }, kinds), copied);
                if (status !== errSecSuccess) {
                    return yield* cf.securityRefused(called, status);
                }
                const signed = yield* cf.readDictionary(owned.adopt(copied[0] ?? 0n, native.CFRelease), sdk.strings.SecCodeCopySigningInformation, called);
                const numbers = yield* Schema.decodeUnknownEffect(SigningNumbers)(signed);
                const algorithm = (value: number) => enumerator(SecCSDigestAlgorithm, value, called);
                return {
                    ...signed,
                    kSecCodeInfoFlags: UndefinedOr.map(numbers.kSecCodeInfoFlags, (bits) => flags(SecCodeSignatureFlags, bits)),
                    kSecCodeInfoStatus: UndefinedOr.map(numbers.kSecCodeInfoStatus, (bits) => flags(kSecCodeInfoStatus, bits)),
                    kSecCodeInfoDigestAlgorithm: numbers.kSecCodeInfoDigestAlgorithm === undefined ? undefined : yield* algorithm(numbers.kSecCodeInfoDigestAlgorithm),
                    kSecCodeInfoDigestAlgorithms: numbers.kSecCodeInfoDigestAlgorithms === undefined ? undefined : yield* Effect.forEach(numbers.kSecCodeInfoDigestAlgorithms, algorithm),
                };
            }, Effect.scoped),
            checkValidity: Effect.fnUntraced(function* <Target extends string | ProcessInstance>(target: Target, checks: readonly Validity<Target>[], requirement?: string) {
                const owned = yield* scopedStack;
                const held = yield* code(target);
                const errors = new BigUint64Array(1);
                const created = new BigUint64Array(1);
                const parsed = requirement === undefined ? errSecSuccess : native.SecRequirementCreateWithStringAndErrors(cf.createValue(requirement, owned), 0, errors, created);
                if (parsed !== errSecSuccess) {
                    return yield* cf.securityRefused(call('checkValidity', 'SecRequirementCreateWithStringAndErrors', subject(target)), parsed, errors[0] ?? 0n);
                }
                const required = requirement === undefined ? 0n : owned.adopt(created[0] ?? 0n, native.CFRelease);
                const bits = mask({ ...SecCSFlags, ...SecStaticCodeCheckValidity }, checks);
                const status = Predicate.isString(target) ? native.SecStaticCodeCheckValidityWithErrors(held, bits, required, errors) : native.SecCodeCheckValidityWithErrors(held, bits, required, errors);
                return status === errSecSuccess ? undefined : yield* cf.securityRefused(call('checkValidity', Predicate.isString(target) ? 'SecStaticCodeCheckValidityWithErrors' : 'SecCodeCheckValidityWithErrors', subject(target)), status, errors[0] ?? 0n);
            }, Effect.scoped),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(Layer.merge(CoreFoundation.layer, DarwinFfi.layer)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const subject = (target: string | ProcessInstance) => (Predicate.isString(target) ? target : target.pid);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessInstance, Processes };
