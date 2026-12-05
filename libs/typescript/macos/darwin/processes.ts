import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import { Array, ByteSize, Context, DateTime, Duration, Effect, Equal, flow, Layer, Option, PlatformError, Predicate, Record, Result, Schema, type Scope } from 'effect';
import { CoreFoundation } from '#/core-foundation';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Call = Parameters<Ffi['Service']['failPosix']>[0];
interface ProcessIdentity {
    readonly pid: number;
    readonly started: DateTime.Utc;
}
interface ProcessSnapshot extends ProcessIdentity {
    readonly ppid: number;
    readonly pgid: number;
    readonly uid: number;
    readonly ruid: number;
    readonly rgid: number;
    readonly stat: keyof typeof sdk.enumerations.p_stat;
    readonly comm: string;
    readonly executable: Option.Option<string>;
}
type SigningInfoFlag<Target> = Target extends string ? Exclude<keyof typeof SIGNING_INFO_FLAGS, 'kSecCSDynamicInformation'> : keyof typeof SIGNING_INFO_FLAGS;
type Validity<Target> = keyof typeof sdk.enumerations.SecCSFlags | (Target extends string ? keyof typeof sdk.enumerations.SecStaticCodeCheckValidity : never);

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIGNING_INFO_FLAGS = {
    ...sdk.enumerations.SecCodeCopySigningInformation,
    kSecCSUseClassicalSignature: sdk.enumerations.SecCSFlags.kSecCSUseClassicalSignature,
    kSecCSUsePostQuantumSignature: sdk.enumerations.SecCSFlags.kSecCSUsePostQuantumSignature,
} as const;
const VALIDITY_FLAGS = { ...sdk.enumerations.SecCSFlags, ...sdk.enumerations.SecStaticCodeCheckValidity } as const;

// --- [MODELS] --------------------------------------------------------------------------

const SigningNumbers = Schema.Struct({
    kSecCodeInfoFlags: Schema.optionalKey(Schema.Int),
    kSecCodeInfoStatus: Schema.optionalKey(Schema.Int),
    kSecCodeInfoDigestAlgorithm: Schema.optionalKey(Schema.Int),
    kSecCodeInfoDigestAlgorithms: Schema.Int.pipe(Schema.Array, Schema.optionalKey),
});

// --- [SERVICES] ------------------------------------------------------------------------

class Processes extends Context.Service<Processes>()('@rasm/darwin/processes', {
    make: Effect.gen(function* () {
        const [{ ffi, native, symbols, readErrno, clearErrno, failPosix, failMach, failSecurity }, cf] = yield* Effect.all([Ffi, CoreFoundation]);
        const { CTL_KERN, KERN_PROC, KERN_PROC_PID, KERN_PROCARGS2, PROC_PIDVNODEPATHINFO, PROC_PIDARCHINFO, PROC_PIDPATHINFO_MAXSIZE, RUSAGE_INFO_V6, TASK_AUDIT_TOKEN, TASK_AUDIT_TOKEN_COUNT, errSecSuccess } = sdk.constants;
        const { kinfo_proc: kinfo, proc_vnodepathinfo: vnodepathinfo, proc_archinfo: archinfo, rusage_info_v6: rusage } = sdk.structs;
        const { p_stat, ri_flags: usageFlags, SecCodeSignatureFlags, kSecCodeInfoStatus, SecCSDigestAlgorithm } = sdk.enumerations;
        const call = (method: string, syscall: string, pathOrDescriptor: number | string): Call => ({ module: Processes.key, method, syscall, pathOrDescriptor });
        const { mach_task_self_: machTaskSelf } = symbols;
        const task = ffi.getUint32(machTaskSelf);
        const timebase = new Uint32Array(2);
        const timed = native.mach_timebase_info(timebase);
        if (timed !== 0) {
            return yield* failMach(call('make', 'mach_timebase_info', 'mach_timebase_info'), timed);
        }
        const numer = BigInt(timebase[0] ?? 0);
        const denom = BigInt(timebase[1] ?? 0);
        if (denom === 0n) {
            return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call('make', 'mach_timebase_info', 'mach_timebase_info'), description: 'mach_timebase_info returned zero denominator' });
        }
        const kernel = (pid: number, method: string) =>
            Effect.suspend(() => {
                const record = Buffer.alloc(kinfo.size);
                const length = BigUint64Array.of(BigInt(record.byteLength));
                if (native.sysctl(Int32Array.of(CTL_KERN, KERN_PROC, KERN_PROC_PID, pid), 4, record, length, null, 0n) !== 0) {
                    return failPosix(call(method, 'sysctl', pid));
                }
                const [read = 0n] = length;
                if (read === 0n) {
                    return Effect.succeedNone;
                }
                return read < BigInt(kinfo.size) ? PlatformError.systemError({ _tag: 'InvalidData', ...call(method, 'sysctl', pid), description: `kinfo_proc wrote ${read} of ${kinfo.size} bytes` }) : Effect.succeedSome(record);
            });
        const verify = Effect.fnUntraced(function* (process: ProcessIdentity, method: string) {
            const current = yield* kernel(process.pid, method);
            const alive = Option.exists(current, (record) => Equal.equals(readStartTime(decodeKinfo(record)), process.started));
            return yield* alive ? Effect.void : PlatformError.systemError({ _tag: 'NotFound', ...call(method, 'sysctl', process.pid), description: `process ${process.pid} started ${DateTime.formatIso(process.started)} exited` });
        });
        const instance = Effect.fnUntraced(function* (pid: number) {
            const record = yield* Effect.fromOption(yield* kernel(pid, 'instance'), () => PlatformError.systemError({ _tag: 'NotFound', ...call('instance', 'sysctl', pid), description: `no process ${pid}` }));
            const path = Buffer.alloc(PROC_PIDPATHINFO_MAXSIZE);
            clearErrno();
            const length = native.proc_pidpath(pid, path, path.length);
            const error = length > 0 ? 0 : readErrno();
            if (error !== 0 && error !== constants.errno.ENOENT && error !== constants.errno.ESRCH) {
                return yield* failPosix(call('instance', 'proc_pidpath', pid), error);
            }
            const executable = length > 0 ? Option.some(path.toString('utf-8', 0, length)) : Option.none<string>();
            const decoded = decodeKinfo(record);
            const found: ProcessSnapshot = {
                pid,
                started: readStartTime(decoded),
                ppid: decoded['kp_eproc.e_ppid'],
                pgid: decoded['kp_eproc.e_pgid'],
                uid: decoded['kp_eproc.e_ucred.cr_uid'],
                ruid: decoded['kp_eproc.e_pcred.p_ruid'],
                rgid: decoded['kp_eproc.e_pcred.p_rgid'],
                stat: yield* Ffi.decodeEnum(p_stat, decoded['kp_proc.p_stat'], call('instance', 'sysctl', pid)),
                comm: decoded['kp_proc.p_comm'],
                executable,
            };
            yield* verify(found, 'instance');
            return found;
        });
        const list: Effect.Effect<readonly ProcessSnapshot[], PlatformError.PlatformError> = Effect.suspend(() => {
            clearErrno();
            const initial = native.proc_listallpids(null, 0);
            if (initial < 0) {
                return failPosix(call('list', 'proc_listallpids', 'all'));
            }
            if (initial === 0) {
                const error = readErrno();
                return error === 0 ? Effect.succeed([]) : failPosix(call('list', 'proc_listallpids', 'all'), error);
            }
            let pids = new Int32Array(Math.max(initial + 32, 64));
            let listed = 0;
            for (let attempt = 0; attempt < 4; attempt += 1) {
                clearErrno();
                listed = native.proc_listallpids(pids, pids.byteLength);
                if (listed < 0) {
                    return failPosix(call('list', 'proc_listallpids', 'all'));
                }
                if (listed === 0) {
                    const error = readErrno();
                    if (error !== 0) {
                        return failPosix(call('list', 'proc_listallpids', 'all'), error);
                    }
                    break;
                }
                if (listed < pids.length) {
                    break;
                }
                if (attempt === 3) {
                    return PlatformError.systemError({ _tag: 'InvalidData', ...call('list', 'proc_listallpids', 'all'), description: `proc_listallpids filled ${listed} pid buffer` });
                }
                pids = new Int32Array(pids.length * 2);
            }
            return Effect.filterMapEffect(
                pids.subarray(0, listed),
                flow(
                    instance,
                    Effect.map(Result.succeed),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                ),
            );
        });
        const releaseRef = (ref: bigint) =>
            Effect.sync(() => {
                if (ref !== 0n) {
                    native.CFRelease(ref);
                }
            });
        const acquireCode = Effect.fnUntraced(function* (target: string | ProcessIdentity, method: string): Effect.fn.Return<bigint, PlatformError.PlatformError, Scope.Scope> {
            const stack = yield* Ffi.scopedStack;
            const held = new BigUint64Array(1);
            const adoptLeaked = () => {
                const [leaked = 0n] = held;
                if (leaked !== 0n) {
                    stack.adopt(leaked, native.CFRelease);
                }
            };
            if (Predicate.isString(target)) {
                const representation = Buffer.from(target);
                const url = native.CFURLCreateFromFileSystemRepresentation(null, representation, representation.byteLength, 0);
                if (url === 0n) {
                    return yield* PlatformError.badArgument({ module: Processes.key, method, description: `path ${target} forms no file URL` });
                }
                const status = native.SecStaticCodeCreateWithPath(stack.adopt(url, native.CFRelease), 0, held);
                if (status !== errSecSuccess) {
                    adoptLeaked();
                    return yield* failSecurity(call(method, 'SecStaticCodeCreateWithPath', target), status);
                }
            } else {
                const name = new Uint32Array(1);
                const named = native.task_name_for_pid(task, target.pid, name);
                if (named !== 0) {
                    yield* verify(target, method);
                    return yield* failMach(call(method, 'task_name_for_pid', target.pid), named);
                }
                const [rawPort = 0] = name;
                if (rawPort === 0) {
                    return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call(method, 'task_name_for_pid', target.pid), description: 'task_name_for_pid returned null port' });
                }
                const port = stack.adopt(rawPort, (right) => {
                    native.mach_port_deallocate(task, right);
                });
                const token = new Uint32Array(TASK_AUDIT_TOKEN_COUNT);
                const tokenCount = Uint32Array.of(TASK_AUDIT_TOKEN_COUNT);
                const tokened = native.task_info(port, TASK_AUDIT_TOKEN, token, tokenCount);
                if (tokened !== 0) {
                    yield* verify(target, method);
                    return yield* failMach(call(method, 'task_info', target.pid), tokened);
                }
                const [writtenCount = 0] = tokenCount;
                if (writtenCount !== TASK_AUDIT_TOKEN_COUNT) {
                    return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call(method, 'task_info', target.pid), description: `task_info wrote ${writtenCount} of ${TASK_AUDIT_TOKEN_COUNT} words` });
                }
                const attributes = yield* Effect.fromResult(cf.createValue({ [sdk.strings.SecCodeCopyGuestWithAttributes.kSecGuestAttributeAudit]: new Uint8Array(token.buffer) }, stack));
                const status = native.SecCodeCopyGuestWithAttributes(null, attributes, 0, held);
                if (status !== errSecSuccess) {
                    adoptLeaked();
                    yield* verify(target, method);
                    return yield* failSecurity(call(method, 'SecCodeCopyGuestWithAttributes', target.pid), status);
                }
            }
            const [ref = 0n] = held;
            if (ref === 0n) {
                return yield* PlatformError.systemError({
                    _tag: 'InvalidData',
                    ...call(method, Predicate.isString(target) ? 'SecStaticCodeCreateWithPath' : 'SecCodeCopyGuestWithAttributes', subject(target)),
                    description: 'Security returned a null code reference',
                });
            }
            return ref;
        }, Effect.scoped);
        const readFixedPidInfo = Effect.fnUntraced(function* (process: ProcessIdentity, method: string, flavor: number, size: number) {
            const info = Buffer.alloc(size);
            clearErrno();
            const written = native.proc_pidinfo(process.pid, flavor, 0n, info, info.length);
            if (written <= 0) {
                const error = readErrno();
                yield* verify(process, method);
                if (written < 0 || error !== 0) {
                    return yield* failPosix(call(method, 'proc_pidinfo', process.pid), error);
                }
            }
            if (written !== info.length) {
                yield* verify(process, method);
                return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call(method, 'proc_pidinfo', process.pid), description: `proc_pidinfo wrote ${written} of ${info.length} bytes` });
            }
            yield* verify(process, method);
            return info;
        });
        const code = (target: string | ProcessIdentity, method: string) => Effect.acquireRelease(acquireCode(target, method), releaseRef).pipe(Effect.tap(() => (Predicate.isString(target) ? Effect.void : verify(target, method))));
        return {
            list,
            instance,
            invocation: Effect.fnUntraced(function* (process: ProcessIdentity) {
                const mib = Int32Array.of(CTL_KERN, KERN_PROCARGS2, process.pid);
                const length = new BigUint64Array(1);
                if (native.sysctl(mib, 3, null, length, null, 0n) !== 0) {
                    const error = readErrno();
                    yield* verify(process, 'invocation');
                    return yield* failPosix(call('invocation', 'sysctl', process.pid), error);
                }
                let area = Buffer.alloc(Math.max(Number(length[0] ?? 0n), 1024));
                let filled = area;
                for (let attempt = 0; attempt < 4; attempt += 1) {
                    length[0] = BigInt(area.byteLength);
                    if (native.sysctl(mib, 3, area, length, null, 0n) === 0) {
                        filled = area.subarray(0, Number(length[0]));
                        break;
                    }
                    const errno = readErrno();
                    if (errno !== constants.errno.ENOMEM || attempt === 3) {
                        yield* verify(process, 'invocation');
                        return yield* failPosix(call('invocation', 'sysctl', process.pid), errno);
                    }
                    area = Buffer.alloc(Math.max(area.byteLength * 2, Number(length[0]), 1024));
                }
                yield* verify(process, 'invocation');
                if (filled.byteLength < Int32Array.BYTES_PER_ELEMENT) {
                    return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call('invocation', 'sysctl', process.pid), description: 'KERN_PROCARGS2 truncated before argc' });
                }
                const count = Ffi.readInt32(filled, 0);
                const zero = filled.indexOf(0, Int32Array.BYTES_PER_ELEMENT);
                if (count < 0 || zero === -1) {
                    return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call('invocation', 'sysctl', process.pid), description: 'KERN_PROCARGS2 malformed exec path' });
                }
                const path = zero - Int32Array.BYTES_PER_ELEMENT;
                const start = Int32Array.BYTES_PER_ELEMENT + (Math.trunc(path / BigUint64Array.BYTES_PER_ELEMENT) + 1) * BigUint64Array.BYTES_PER_ELEMENT;
                if (start > filled.byteLength) {
                    return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call('invocation', 'sysctl', process.pid), description: 'KERN_PROCARGS2 truncated before argv' });
                }
                if (filled.byteLength > start && filled[filled.byteLength - 1] !== 0) {
                    return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call('invocation', 'sysctl', process.pid), description: 'KERN_PROCARGS2 missing trailing NUL' });
                }
                const strings = filled.byteLength === start ? [] : filled.toString('utf-8', start).split('\0').slice(0, -1);
                if (strings.length < count) {
                    return yield* PlatformError.systemError({ _tag: 'InvalidData', ...call('invocation', 'sysctl', process.pid), description: `KERN_PROCARGS2 held ${strings.length} of ${count} arguments` });
                }
                const args: readonly string[] = strings.slice(0, count);
                const variables = strings.slice(count);
                const end = variables.indexOf('');
                const environment: Option.Option<Record.ReadonlyRecord<string, string>> =
                    end === -1
                        ? Option.none()
                        : Option.some(
                              Record.fromEntries(
                                  Array.filterMap(variables.slice(0, end).toReversed(), (variable) => {
                                      const equals = variable.indexOf('=');
                                      return equals <= 0 ? Result.failVoid : Result.succeed([variable.slice(0, equals), variable.slice(equals + 1)] as const);
                                  }),
                              ),
                          );
                return { arguments: args, environment };
            }),
            workingDirectory: Effect.fnUntraced(function* (process: ProcessIdentity) {
                const info = yield* readFixedPidInfo(process, 'workingDirectory', PROC_PIDVNODEPATHINFO, vnodepathinfo.size);
                return decodeVnodePath(info)['pvi_cdir.vip_path'];
            }),
            architecture: Effect.fnUntraced(function* (process: ProcessIdentity) {
                const info = yield* readFixedPidInfo(process, 'architecture', PROC_PIDARCHINFO, archinfo.size);
                const { p_cputype: type, p_cpusubtype: subtype } = decodeArchitecture(info);
                const name = ffi.toString(native.macho_arch_name_for_cpu_type(type, subtype));
                return name ?? (yield* PlatformError.systemError({ _tag: 'InvalidData', ...call('architecture', 'macho_arch_name_for_cpu_type', process.pid), description: `cpu type ${type} subtype ${subtype} names no architecture` }));
            }),
            resourceUsage: Effect.fnUntraced(function* (process: ProcessIdentity) {
                const usage = Buffer.alloc(rusage.size);
                clearErrno();
                if (native.proc_pid_rusage(process.pid, RUSAGE_INFO_V6, usage) !== 0) {
                    const error = readErrno();
                    yield* verify(process, 'resourceUsage');
                    return yield* failPosix(call('resourceUsage', 'proc_pid_rusage', process.pid), error);
                }
                yield* verify(process, 'resourceUsage');
                const view = new DataView(usage.buffer, usage.byteOffset, usage.byteLength);
                const { ri_flags: bits, ...counts } = decodeUsage(view);
                return {
                    ...counts,
                    ri_flags: decodeFlags(usageFlags, bits),
                    ...Record.map(decodeTicks(view), (ticks) => Duration.nanos((ticks * numer) / denom)),
                    ...Record.map(decodeBytes(view), ByteSize.bytes),
                };
            }),
            signingInformation: Effect.fnUntraced(function* <Target extends string | ProcessIdentity>(target: Target, kinds: readonly SigningInfoFlag<Target>[]) {
                const stack = yield* Ffi.scopedStack;
                const copied = new BigUint64Array(1);
                const called = call('signingInformation', 'SecCodeCopySigningInformation', subject(target));
                const status = native.SecCodeCopySigningInformation(yield* code(target, 'signingInformation'), mask(SIGNING_INFO_FLAGS, kinds), copied);
                const [ref = 0n] = copied;
                const adopted = ref === 0n ? 0n : stack.adopt(ref, native.CFRelease);
                if (status !== errSecSuccess) {
                    return yield* failSecurity(called, status);
                }
                const signed = yield* cf.readDictionary(adopted, sdk.strings.SecCodeCopySigningInformation, called);
                const numbers = yield* Schema.decodeEffect(SigningNumbers)(signed);
                const algorithm = (value: number) => Ffi.decodeEnum(SecCSDigestAlgorithm, value, called);
                const kSecCodeInfoDigestAlgorithm = numbers.kSecCodeInfoDigestAlgorithm === undefined ? Option.none() : Option.some(yield* algorithm(numbers.kSecCodeInfoDigestAlgorithm));
                const kSecCodeInfoDigestAlgorithms = numbers.kSecCodeInfoDigestAlgorithms === undefined ? Option.none() : Option.some(yield* Effect.forEach(numbers.kSecCodeInfoDigestAlgorithms, algorithm));
                return {
                    ...signed,
                    ...Option.getOrUndefined(Option.map(Option.fromUndefinedOr(numbers.kSecCodeInfoFlags), (bits) => ({ kSecCodeInfoFlags: decodeFlags(SecCodeSignatureFlags, bits) }))),
                    ...Option.getOrUndefined(Option.map(Option.fromUndefinedOr(numbers.kSecCodeInfoStatus), (bits) => ({ kSecCodeInfoStatus: decodeFlags(kSecCodeInfoStatus, bits) }))),
                    ...Option.getOrUndefined(Option.map(kSecCodeInfoDigestAlgorithm, (value) => ({ kSecCodeInfoDigestAlgorithm: value }))),
                    ...Option.getOrUndefined(Option.map(kSecCodeInfoDigestAlgorithms, (values) => ({ kSecCodeInfoDigestAlgorithms: values }))),
                };
            }, Effect.scoped),
            checkValidity: Effect.fnUntraced(function* <Target extends string | ProcessIdentity>(target: Target, checks: readonly Validity<Target>[], requirement?: string) {
                const stack = yield* Ffi.scopedStack;
                const held = yield* code(target, 'checkValidity');
                const errors = new BigUint64Array(1);
                const created = new BigUint64Array(1);
                let required = 0n;
                if (requirement !== undefined) {
                    const parsed = native.SecRequirementCreateWithStringAndErrors(yield* Effect.fromResult(cf.createValue(requirement, stack)), 0, errors, created);
                    const [parseError = 0n] = errors;
                    const adoptedError = parseError === 0n ? 0n : stack.adopt(parseError, native.CFRelease);
                    const [reqRef = 0n] = created;
                    required = reqRef === 0n ? 0n : stack.adopt(reqRef, native.CFRelease);
                    if (parsed !== errSecSuccess) {
                        return yield* failSecurity(call('checkValidity', 'SecRequirementCreateWithStringAndErrors', subject(target)), parsed, adoptedError);
                    }
                }
                const bits = mask(VALIDITY_FLAGS, checks);
                errors[0] = 0n;
                const status = Predicate.isString(target) ? native.SecStaticCodeCheckValidityWithErrors(held, bits, required, errors) : native.SecCodeCheckValidityWithErrors(held, bits, required, errors);
                const [checkError = 0n] = errors;
                const adoptedCheckError = checkError === 0n ? 0n : stack.adopt(checkError, native.CFRelease);
                return yield* status === errSecSuccess ? Effect.void : failSecurity(call('checkValidity', Predicate.isString(target) ? 'SecStaticCodeCheckValidityWithErrors' : 'SecCodeCheckValidityWithErrors', subject(target)), status, adoptedCheckError);
            }, Effect.scoped),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide([CoreFoundation.layer, Ffi.layer]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeKinfo = Ffi.decodeStruct(sdk.structs.kinfo_proc.fields);
const decodeVnodePath = Ffi.decodeStruct(sdk.structs.proc_vnodepathinfo.fields);
const decodeArchitecture = Ffi.decodeStruct(sdk.structs.proc_archinfo.fields);
const decodeUsage = Ffi.decodeStruct(sdk.structs.rusage_info_v6.fields);
const decodeTicks = Ffi.decodeStruct(sdk.structs.rusage_info_v6.units.mach_absolute_time);
const decodeBytes = Ffi.decodeStruct(sdk.structs.rusage_info_v6.units.bytes);
const readStartTime = (values: ReturnType<typeof decodeKinfo>) => DateTime.makeUnsafe(Number(values['kp_proc.p_starttime.tv_sec']) * 1000 + Math.trunc(values['kp_proc.p_starttime.tv_usec'] / 1000));
const mask = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, members: readonly Name[]) =>
    Array.reduce(members, 0, (bits, member) => {
        const bit = group[member];
        return (bits | bit) >>> 0;
    });
function decodeFlags<const Name extends string>(group: Record.ReadonlyRecord<Name, number>, bits: bigint): readonly (Name | bigint)[];
function decodeFlags<const Name extends string>(group: Record.ReadonlyRecord<Name, number>, bits: number): readonly (Name | number)[];
function decodeFlags<const Name extends string>(group: Record.ReadonlyRecord<Name, number>, bits: number | bigint): readonly (Name | number | bigint)[] {
    const value = Predicate.isBigInt(bits) ? BigInt.asUintN(64, bits) : BigInt(bits < 0 ? bits >>> 0 : bits);
    const named = Array.filterMap(Record.toEntries(group), ([name, flag]) => (flag !== 0 && (value & BigInt(flag)) === BigInt(flag) ? Result.succeed(name) : Result.failVoid));
    const known = Array.reduce(named, 0n, (acc, name) => {
        const bit = BigInt(group[name]);
        return acc | bit;
    });
    const remaining = value & ~known;
    const unnamed = Array.unfold(remaining, (rest) => {
        if (rest === 0n) {
            return Option.none();
        }
        const lowest = rest & -rest;
        return Option.some([Predicate.isBigInt(bits) ? lowest : Number(lowest), rest & (rest - 1n)] as const);
    });
    return [...named, ...unnamed];
}
const subject = (target: string | ProcessIdentity) => (Predicate.isString(target) ? target : target.pid);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Processes };
