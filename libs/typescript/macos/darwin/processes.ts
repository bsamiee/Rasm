import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import { Array, ByteSize, Context, DateTime, Duration, Effect, Equal, Function, Layer, Option, PlatformError, Predicate, Record, Result, Schema, Stream, Struct, flow } from 'effect';
import { Ffi } from '#/ffi';
import { CoreFoundation } from '#/frameworks/core-foundation';
import { Notifications } from '#/notifications';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const SIGNING_INFO_FLAGS = { ...sdk.enumerations.SecCodeCopySigningInformation, ...Struct.pick(sdk.enumerations.SecCSFlags, ['kSecCSUseClassicalSignature', 'kSecCSUsePostQuantumSignature']) };

// --- [TYPES] ---------------------------------------------------------------------------

interface ProcessIdentity {
    readonly pid: number;
    readonly started: DateTime.Utc;
}

const SigningNumbers = Schema.Struct({
    kSecCodeInfoFlags: Schema.OptionFromOptionalKey(Schema.Int),
    kSecCodeInfoStatus: Schema.OptionFromOptionalKey(Schema.Int),
    kSecCodeInfoDigestAlgorithm: Schema.OptionFromOptionalKey(Schema.Int),
    kSecCodeInfoDigestAlgorithms: Schema.Int.pipe(Schema.Array, Schema.OptionFromOptionalKey),
});

class Processes extends Context.Service<Processes>()('@rasm/darwin/processes', {
    make: Effect.gen(function* () {
        const [{ ffi, functions, symbols, checkErrno, checkMach }, cf, notifications] = yield* Effect.all([Ffi, CoreFoundation, Notifications]);
        const { CTL_KERN, KERN_PROC, KERN_PROC_PID, KERN_PROCARGS2, PROC_PIDVNODEPATHINFO, PROC_PIDARCHINFO, PROC_PIDTASKINFO, PROC_PIDLISTFDS, PROC_PIDPATHINFO_MAXSIZE, RUSAGE_INFO_V6, TASK_AUDIT_TOKEN, TASK_AUDIT_TOKEN_COUNT } = sdk.constants;
        const call = (method: string, syscall: { readonly name: string }, target: number | string | ProcessIdentity): Parameters<Ffi['Service']['failPosix']>[0] => ({
            module: Processes.key,
            method,
            syscall: syscall.name,
            pathOrDescriptor: Predicate.isString(target) || Predicate.isNumber(target) ? target : target.pid,
        });
        const { DISPATCH_PROC_EXEC, DISPATCH_PROC_EXIT } = sdk.enumerations.dispatch_source_proc_flags_t;
        const { mach_task_self_, _dispatch_source_type_proc } = symbols;
        const task = ffi.getUint32(mach_task_self_());
        const timebase = new Uint32Array(2);
        yield* checkMach(call('make', functions.mach_timebase_info, 'mach_timebase_info'), () => functions.mach_timebase_info(timebase));
        const [numer = 0, denom = 0] = timebase;
        const kernel = (pid: number, method: string) =>
            Effect.suspend(() => {
                const record = Buffer.alloc(sdk.structs.kinfo_proc.size);
                const length = BigUint64Array.of(BigInt(record.byteLength));
                return checkErrno(call(method, functions.sysctl, pid), () => functions.sysctl(Int32Array.of(CTL_KERN, KERN_PROC, KERN_PROC_PID, pid), 4, record, length, null, 0n)).pipe(
                    Effect.map(() => (length[0] === 0n ? Option.none() : Option.some(Ffi.decodeStruct(sdk.structs.kinfo_proc.fields)(record)))),
                    Effect.map(Option.map((values) => ({ values, started: DateTime.makeUnsafe(Number(values['kp_proc.p_starttime.tv_sec']) * 1000 + Math.trunc(values['kp_proc.p_starttime.tv_usec'] / 1000)) }))),
                );
            });
        const verify = (process: ProcessIdentity, method: string) =>
            kernel(process.pid, method).pipe(
                Effect.filterOrFail(
                    Option.exists(({ started }) => Equal.equals(started, process.started)),
                    () => PlatformError.systemError({ _tag: 'NotFound', ...call(method, functions.sysctl, process), description: `process ${process.pid} started ${DateTime.formatIso(process.started)} exited` }),
                ),
                Effect.asVoid,
            );
        const verified = <A, R>(process: ProcessIdentity, method: string, effect: Effect.Effect<A, PlatformError.PlatformError, R>) =>
            effect.pipe(
                Effect.exit,
                Effect.tap(() => verify(process, method)),
                Effect.flatten,
            );
        const instance = Effect.fnUntraced(function* (pid: number) {
            const { values, started } = yield* Effect.fromOption(yield* kernel(pid, 'instance'), () => PlatformError.systemError({ _tag: 'NotFound', ...call('instance', functions.sysctl, pid), description: `no process ${pid}` }));
            const path = Buffer.alloc(PROC_PIDPATHINFO_MAXSIZE);
            const written = yield* checkErrno(
                call('instance', functions.proc_pidpath, pid),
                () => functions.proc_pidpath(pid, path, path.length),
                (length, errno) => length <= 0 && ![0, constants.errno.ENOENT, constants.errno.ESRCH].includes(errno),
            );
            const found = {
                pid,
                started,
                ppid: values['kp_eproc.e_ppid'],
                pgid: values['kp_eproc.e_pgid'],
                uid: values['kp_eproc.e_ucred.cr_uid'],
                ruid: values['kp_eproc.e_pcred.p_ruid'],
                rgid: values['kp_eproc.e_pcred.p_rgid'],
                stat: yield* Ffi.decodeEnum(sdk.enumerations.p_stat, values['kp_proc.p_stat'], call('instance', functions.sysctl, pid)),
                comm: values['kp_proc.p_comm'],
                executable: Option.liftPredicate(written, (length) => length > 0).pipe(Option.map((length) => path.toString('utf-8', 0, length))),
            };
            yield* verify(found, 'instance');
            return found;
        });
        const listPids = (capacity: number): Effect.Effect<Int32Array, PlatformError.PlatformError> =>
            Effect.suspend(() => {
                const pids = new Int32Array(capacity);
                return checkErrno(call('list', functions.proc_listallpids, 'all'), () => functions.proc_listallpids(pids, pids.byteLength)).pipe(
                    Effect.map((listed) => pids.subarray(0, listed)),
                    Effect.filterOrElse(
                        (listed) => listed.length < capacity,
                        () => listPids(capacity * 2),
                    ),
                );
            });
        const readPidInfo = (flavor: number, size: number) => (process: ProcessIdentity, method: string) =>
            Effect.suspend(() => {
                const info = Buffer.alloc(size);
                return checkErrno(call(method, functions.proc_pidinfo, process), () => functions.proc_pidinfo(process.pid, flavor, 0n, info, info.length)).pipe(
                    Effect.filterOrFail(
                        (written) => written === info.length,
                        (written) => PlatformError.systemError({ _tag: 'InvalidData', ...call(method, functions.proc_pidinfo, process), description: `proc_pidinfo wrote ${written} of ${info.length} bytes` }),
                    ),
                    (read) => verified(process, method, read),
                    Effect.as(info),
                );
            });
        const listDescriptors = (process: ProcessIdentity, capacity: number): Effect.Effect<number, PlatformError.PlatformError> =>
            Effect.suspend(() => {
                const listed = Buffer.alloc(capacity);
                return checkErrno(call('descriptors', functions.proc_pidinfo, process), () => functions.proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0n, listed, capacity)).pipe(
                    Effect.filterOrElse(
                        (written) => written < capacity,
                        () => listDescriptors(process, capacity * 2),
                    ),
                );
            });
        const code = (target: string | ProcessIdentity, method: string) =>
            Predicate.isString(target)
                ? Effect.gen(function* () {
                      const url = yield* Effect.fromOption(cf.adopt(yield* Ffi.scopedStack, functions.CFURLCreateFromFileSystemRepresentation(null, Buffer.from(target), Buffer.byteLength(target), 0)), (): PlatformError.PlatformError =>
                          PlatformError.badArgument({ module: Processes.key, method, description: `path ${target} forms no file URL` }),
                      );
                      return yield* cf.checkStatus(call(method, functions.SecStaticCodeCreateWithPath, target), ({ result }) => functions.SecStaticCodeCreateWithPath(url, 0, result));
                  })
                : Effect.gen(function* () {
                      const stack = yield* Ffi.scopedStack;
                      const name = new Uint32Array(1);
                      yield* checkMach(call(method, functions.task_name_for_pid, target), () => functions.task_name_for_pid(task, target.pid, name));
                      const port = stack.adopt(name[0] ?? 0, (right) => {
                          functions.mach_port_deallocate(task, right);
                      });
                      const token = new Uint32Array(TASK_AUDIT_TOKEN_COUNT);
                      yield* checkMach(call(method, functions.task_info, target), () => functions.task_info(port, TASK_AUDIT_TOKEN, token, Uint32Array.of(TASK_AUDIT_TOKEN_COUNT)));
                      const attributes = yield* Effect.fromResult(cf.createValue({ [sdk.strings.SecCodeCopyGuestWithAttributes.kSecGuestAttributeAudit]: new Uint8Array(token.buffer) }, stack));
                      return yield* cf.checkStatus(call(method, functions.SecCodeCopyGuestWithAttributes, target), ({ result }) => functions.SecCodeCopyGuestWithAttributes(null, attributes, 0, result));
                  }).pipe((acquire) => verified(target, method, acquire));
        return {
            list: checkErrno(call('list', functions.proc_listallpids, 'all'), () => functions.proc_listallpids(null, 0)).pipe(
                Effect.flatMap((count) => listPids(Math.max(count + 32, 64))),
                Effect.flatMap(
                    Effect.filterMapEffect(
                        flow(
                            instance,
                            Effect.map(Result.succeed),
                            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                        ),
                    ),
                ),
            ),
            instance,
            watch: (pid: number) =>
                Stream.unwrap(
                    Effect.gen(function* () {
                        const name = `${Processes.key}/${pid}`;
                        const posted = yield* notifications.watch([name]);
                        yield* notifications.relay(name, { type: _dispatch_source_type_proc(), handle: BigInt(pid), mask: BigInt(DISPATCH_PROC_EXEC) | BigInt(DISPATCH_PROC_EXIT) });
                        return instance(pid).pipe(Stream.fromEffect, Stream.concat(Stream.mapEffect(posted, () => instance(pid))), Stream.changes);
                    }),
                ),
            invocation: Effect.fnUntraced(function* (process: ProcessIdentity) {
                const read = (area: Buffer | null) => {
                    const length = BigUint64Array.of(BigInt(area?.byteLength ?? 0));
                    return verified(
                        process,
                        'invocation',
                        checkErrno(call('invocation', functions.sysctl, process), () => functions.sysctl(Int32Array.of(CTL_KERN, KERN_PROCARGS2, process.pid), 3, area, length, null, 0n)),
                    ).pipe(Effect.map(() => Number(length[0])));
                };
                const area = Buffer.alloc(Math.max(yield* read(null), 1024));
                const filled = area.subarray(0, yield* read(area));
                const count = new Int32Array(area.buffer, area.byteOffset, 1)[0] ?? 0;
                const zero = filled.indexOf(0, Int32Array.BYTES_PER_ELEMENT);
                const strings = filled.toString('utf-8', Int32Array.BYTES_PER_ELEMENT + (Math.trunc((zero - Int32Array.BYTES_PER_ELEMENT) / BigUint64Array.BYTES_PER_ELEMENT) + 1) * BigUint64Array.BYTES_PER_ELEMENT).split('\0');
                yield* Option.liftPredicate(strings, (held) => zero !== -1 && held.at(-1) === '' && held.length > count).pipe(
                    Effect.fromOption(() => PlatformError.systemError({ _tag: 'InvalidData', ...call('invocation', functions.sysctl, process), description: `KERN_PROCARGS2 held ${strings.length - 1} strings for ${count} arguments` })),
                );
                const variables = strings.slice(count, -1);
                const end = variables.indexOf('');
                const environment = Record.fromEntries(Array.filterMap(variables.slice(0, end).toReversed(), (variable) => Result.liftPredicate(variable.indexOf('='), (equals) => equals > 0, Function.constVoid).pipe(Result.map((equals) => [variable.slice(0, equals), variable.slice(equals + 1)] as const))));
                return { executable: filled.toString('utf-8', Int32Array.BYTES_PER_ELEMENT, zero), arguments: strings.slice(0, count), environment: end === -1 ? Option.none() : Option.some(environment) };
            }),
            workingDirectory: (process: ProcessIdentity) => readPidInfo(PROC_PIDVNODEPATHINFO, sdk.structs.proc_vnodepathinfo.size)(process, 'workingDirectory').pipe(Effect.map(flow(Ffi.decodeStruct(sdk.structs.proc_vnodepathinfo.fields), Struct.get('pvi_cdir.vip_path')))),
            architecture: (process: ProcessIdentity) =>
                readPidInfo(PROC_PIDARCHINFO, sdk.structs.proc_archinfo.size)(process, 'architecture').pipe(
                    Effect.map(Ffi.decodeStruct(sdk.structs.proc_archinfo.fields)),
                    Effect.flatMap(({ p_cputype, p_cpusubtype }) =>
                        Effect.fromOption(Option.fromNullishOr(ffi.toString(functions.macho_arch_name_for_cpu_type(p_cputype, p_cpusubtype))), () =>
                            PlatformError.systemError({ _tag: 'InvalidData', ...call('architecture', functions.macho_arch_name_for_cpu_type, process), description: `cpu type ${p_cputype} subtype ${p_cpusubtype} names no architecture` }),
                        ),
                    ),
                ),
            taskInfo: (process: ProcessIdentity) =>
                readPidInfo(PROC_PIDTASKINFO, sdk.structs.proc_taskinfo.size)(process, 'taskInfo').pipe(Effect.map((info) => ({ ...Ffi.decodeStruct(sdk.structs.proc_taskinfo.fields)(info), ...Record.map(Ffi.decodeStruct(sdk.structs.proc_taskinfo.units.bytes)(info), ByteSize.bytes) }))),
            descriptors: (process: ProcessIdentity) =>
                verified(process, 'descriptors', checkErrno(call('descriptors', functions.proc_pidinfo, process), () => functions.proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0n, null, 0)).pipe(Effect.flatMap((needed) => listDescriptors(process, needed + sdk.structs.proc_fdinfo.size * 16)))).pipe(
                    Effect.map((written) => written / sdk.structs.proc_fdinfo.size),
                ),
            resourceUsage: (process: ProcessIdentity) =>
                Effect.suspend(() => {
                    const usage = Buffer.alloc(sdk.structs.rusage_info_v6.size);
                    return verified(
                        process,
                        'resourceUsage',
                        checkErrno(call('resourceUsage', functions.proc_pid_rusage, process), () => functions.proc_pid_rusage(process.pid, RUSAGE_INFO_V6, usage)),
                    ).pipe(
                        Effect.map(() => {
                            const { ri_flags, ...counts } = Ffi.decodeStruct(sdk.structs.rusage_info_v6.fields)(usage);
                            return {
                                ...counts,
                                ri_flags: decodeFlags(sdk.enumerations.ri_flags, ri_flags),
                                ...Record.map(Ffi.decodeStruct(sdk.structs.rusage_info_v6.units.mach_absolute_time)(usage), (ticks) => Duration.nanos((ticks * BigInt(numer)) / BigInt(denom))),
                                ...Record.map(Ffi.decodeStruct(sdk.structs.rusage_info_v6.units.bytes)(usage), ByteSize.bytes),
                            };
                        }),
                    );
                }),
            signingInformation: Effect.fnUntraced(function* <Target extends string | ProcessIdentity>(target: Target, kinds: readonly (Target extends string ? Exclude<keyof typeof SIGNING_INFO_FLAGS, 'kSecCSDynamicInformation'> : keyof typeof SIGNING_INFO_FLAGS)[]) {
                const called = call('signingInformation', functions.SecCodeCopySigningInformation, target);
                const held = yield* code(target, 'signingInformation');
                const signed = yield* cf.checkStatus(called, ({ result }) => functions.SecCodeCopySigningInformation(held, mask(SIGNING_INFO_FLAGS, kinds), result)).pipe(Effect.flatMap((information) => cf.readDictionary(information, sdk.strings.SecCodeCopySigningInformation, called)));
                const numbers = yield* decodeSigningNumbers(signed).pipe(Effect.mapError((cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'InvalidData', ...called, description: cause.message, cause })));
                const algorithm = (value: number) => Ffi.decodeEnum(sdk.enumerations.SecCSDigestAlgorithm, value, called);
                return {
                    ...signed,
                    ...numbers.kSecCodeInfoFlags.pipe(
                        Option.map((bits) => ({ kSecCodeInfoFlags: decodeFlags(sdk.enumerations.SecCodeSignatureFlags, bits) })),
                        Option.getOrUndefined,
                    ),
                    ...numbers.kSecCodeInfoStatus.pipe(
                        Option.map((bits) => ({ kSecCodeInfoStatus: decodeFlags(sdk.enumerations.kSecCodeInfoStatus, bits) })),
                        Option.getOrUndefined,
                    ),
                    ...(yield* numbers.kSecCodeInfoDigestAlgorithm.pipe(Option.map(algorithm), Effect.transposeOption, Effect.map(Option.map((name) => ({ kSecCodeInfoDigestAlgorithm: name }))), Effect.map(Option.getOrUndefined))),
                    ...(yield* numbers.kSecCodeInfoDigestAlgorithms.pipe(Option.map(Effect.forEach(algorithm)), Effect.transposeOption, Effect.map(Option.map((names) => ({ kSecCodeInfoDigestAlgorithms: names }))), Effect.map(Option.getOrUndefined))),
                };
            }, Effect.scoped),
            checkValidity: Effect.fnUntraced(function* <Target extends string | ProcessIdentity>(target: Target, checks: readonly (keyof typeof sdk.enumerations.SecCSFlags | (Target extends string ? keyof typeof sdk.enumerations.SecStaticCodeCheckValidity : never))[], requirement?: string) {
                const held = yield* code(target, 'checkValidity');
                const stack = yield* Ffi.scopedStack;
                const required = yield* Option.fromUndefinedOr(requirement).pipe(
                    Option.map((text) => Effect.fromResult(cf.createValue(text, stack))),
                    Option.map(Effect.flatMap((parsed) => cf.checkStatus(call('checkValidity', functions.SecRequirementCreateWithStringAndErrors, target), ({ result, error }) => functions.SecRequirementCreateWithStringAndErrors(parsed, 0, error, result)))),
                    Effect.transposeOption,
                );
                const check = Predicate.isString(target) ? functions.SecStaticCodeCheckValidityWithErrors : functions.SecCodeCheckValidityWithErrors;
                yield* cf.checkStatus(call('checkValidity', check, target), ({ error }) =>
                    check(
                        held,
                        mask({ ...sdk.enumerations.SecCSFlags, ...sdk.enumerations.SecStaticCodeCheckValidity }, checks),
                        Option.getOrElse(required, () => 0n),
                        error,
                    ),
                );
            }, Effect.scoped),
        };
    }),
}) {
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide([CoreFoundation.layer, Notifications.layer, Ffi.layer]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSigningNumbers = Schema.decodeEffect(SigningNumbers);

const mask = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, members: readonly Name[]) => members.map((member) => group[member]).reduce((bits, flag) => bits | flag, 0) >>> 0;
function decodeFlags<const Name extends string>(group: Record.ReadonlyRecord<Name, number>, bits: bigint): readonly (Name | bigint)[];
function decodeFlags<const Name extends string>(group: Record.ReadonlyRecord<Name, number>, bits: number): readonly (Name | number)[];
function decodeFlags<const Name extends string>(group: Record.ReadonlyRecord<Name, number>, bits: number | bigint): readonly (Name | number | bigint)[] {
    const value = Predicate.isBigInt(bits) ? BigInt.asUintN(64, bits) : BigInt(bits >>> 0);
    const named = Record.keys(group).filter((name) => group[name] !== 0 && (value & BigInt(group[name])) === BigInt(group[name]));
    return [
        ...named,
        ...Array.unfold(
            Array.reduce(named, value, (rest, name) => rest & ~BigInt(group[name])),
            (rest) => Option.map(Option.liftPredicate(rest & -rest, Predicate.isTruthy), (lowest) => [Predicate.isBigInt(bits) ? lowest : Number(lowest), rest & ~lowest] as const),
        ),
    ];
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Processes };
