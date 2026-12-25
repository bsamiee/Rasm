import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import { Array, ByteSize, Context, DateTime, Duration, Effect, Function, Layer, Option, type PlatformError, Record, Result, Schema, Stream, String, Struct } from 'effect';
import { Ffi } from '#/ffi';
import { DarwinNotifications } from '#/notifications';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

const Instance = Schema.Struct({ pid: Schema.Int, instance: Schema.String });
type Instance = typeof Instance.Type;

const Entry = Schema.Struct({ ...Instance.fields, started: Schema.DateTimeUtc, ...Struct.Record(['ppid', 'pgid', 'uid', 'ruid', 'rgid'], Schema.Int), stat: Schema.Literals(Struct.keys(sdk.enumerations.p_stat)), comm: Schema.String, executable: Schema.Option(Schema.String) });

class Processes extends Context.Service<Processes>()('@rasm/darwin/processes', {
    make: Effect.gen(function* () {
        const [{ ffi, functions, checkErrno, checkMach, sysctl }, notifications] = yield* Effect.all([Ffi, DarwinNotifications]);
        const { CTL_KERN, KERN_PROC, KERN_PROC_ALL, KERN_PROC_PID, KERN_PROCARGS2, PROC_PIDVNODEPATHINFO, PROC_PIDARCHINFO, PROC_PIDTASKINFO, PROC_PIDLISTFDS, PROC_PIDPATHINFO_MAXSIZE, PROC_PIDFDVNODEPATHINFO, PROX_FDTYPE_VNODE, FWRITE, RUSAGE_INFO_V6 } = sdk.constants;
        const { kinfo_proc, proc_archinfo, proc_fdinfo, proc_taskinfo, proc_vnodepathinfo, rusage_info_v6, vnode_fdinfowithpath } = sdk.structs;
        const module: string = Processes.key;
        const call = Ffi.describeCall(module);
        const timebase = new Uint32Array(2);
        yield* checkMach(call('make', functions.mach_timebase_info), () => functions.mach_timebase_info(timebase));
        const [numer = 0, denom = 0] = timebase;

        // --- [RECORDS]

        const find = (pid: number, method: string) =>
            Effect.suspend(() => {
                const record = Buffer.alloc(kinfo_proc.size);
                return sysctl(call(method, undefined, pid), Int32Array.of(CTL_KERN, KERN_PROC, KERN_PROC_PID, pid))(record).pipe(Effect.map((length) => Array.head(decodeRecords(record.subarray(0, length)))));
            });
        const readTable = Ffi.readRows(kinfo_proc.size, sysctl(call('list'), Int32Array.of(CTL_KERN, KERN_PROC, KERN_PROC_ALL))).pipe(Effect.map(decodeRecords));
        const toEntry = Effect.fnUntraced(function* (record: ReturnType<typeof decodeRecords>[number], method: string) {
            const pid = record['kp_proc.p_pid'];
            const path = Buffer.alloc(PROC_PIDPATHINFO_MAXSIZE);
            const pathLength = yield* checkErrno(
                call(method, functions.proc_pidpath, pid),
                () => functions.proc_pidpath(pid, path, path.length),
                (length, errno) => length <= 0 && ![0, constants.errno.ENOENT, constants.errno.ESRCH].includes(errno),
            );
            return {
                pid,
                instance: instanceOf(record),
                started: DateTime.makeUnsafe(startOf(record)),
                ppid: record['kp_eproc.e_ppid'],
                pgid: record['kp_eproc.e_pgid'],
                uid: record['kp_eproc.e_ucred.cr_uid'],
                ruid: record['kp_eproc.e_pcred.p_ruid'],
                rgid: record['kp_eproc.e_pcred.p_rgid'],
                stat: yield* Ffi.decodeEnum(sdk.enumerations.p_stat, record['kp_proc.p_stat'], call(method, functions.sysctl, pid)),
                comm: record['kp_proc.p_comm'],
                executable: Option.liftPredicate(path.toString('utf-8', 0, Math.max(pathLength, 0)), String.isNonEmpty),
            };
        });
        const verify = ({ pid, instance }: Instance, method: string) =>
            find(pid, method).pipe(
                Effect.filterOrFail(
                    Option.exists((record) => instanceOf(record) === instance),
                    () => Ffi.notFoundError(call(method, functions.sysctl, pid), `instance ${instance} of process ${pid} exited`),
                ),
                Effect.asVoid,
            );
        const withVerifiedProcess =
            (process: Instance, method: string) =>
            <A, R>(question: Effect.Effect<A, PlatformError.PlatformError, R>) =>
                question.pipe(
                    Effect.exit,
                    Effect.tap(() => verify(process, method)),
                    Effect.flatten,
                );
        const read = Effect.fnUntraced(function* (pid: number) {
            const record = yield* Effect.flatMap(
                find(pid, 'instance'),
                Effect.fromOption(() => Ffi.notFoundError(call('instance', functions.sysctl, pid), `no process ${pid}`)),
            );
            const entry = yield* toEntry(record, 'instance');
            return yield* Effect.as(verify(entry, 'instance'), entry);
        });

        // --- [INFORMATION]

        const readInfo = Effect.fnUntraced(function* (process: Instance, method: string, flavor: number, size: number) {
            const info = Buffer.alloc(size);
            const called = call(method, functions.proc_pidinfo, process.pid);
            const length = yield* checkErrno(called, () => functions.proc_pidinfo(process.pid, flavor, 0n, info, size), isUnread).pipe(withVerifiedProcess(process, method));
            return yield* length === size ? Effect.succeed(info) : Effect.fail(Ffi.invalidError(called, `wrote ${length} of ${size} bytes`));
        });
        const listDescriptors = ({ pid }: Instance, method: string) => Ffi.readRows(proc_fdinfo.size, (area) => checkErrno(call(method, functions.proc_pidinfo, pid), () => functions.proc_pidinfo(pid, PROC_PIDLISTFDS, 0n, area, area?.length ?? 0), isUnread)).pipe(Effect.map(decodeDescriptors));
        const readFile = Effect.fnUntraced(
            function* ({ pid }: Instance, descriptor: number) {
                const info = Buffer.alloc(vnode_fdinfowithpath.size);
                yield* checkErrno(call('openFiles', functions.proc_pidfdinfo, pid), () => functions.proc_pidfdinfo(pid, descriptor, PROC_PIDFDVNODEPATHINFO, info, info.length), isUnread);
                const file = decodeFile(info);
                return {
                    descriptor,
                    path: Option.liftPredicate(file['pvip.vip_path'], String.isNonEmpty),
                    mode: file['pvip.vip_vi.vi_stat.vst_mode'],
                    links: file['pvip.vip_vi.vi_stat.vst_nlink'],
                    modified: DateTime.makeUnsafe(Number(file['pvip.vip_vi.vi_stat.vst_mtime']) * 1000 + Math.trunc(Number(file['pvip.vip_vi.vi_stat.vst_mtimensec']) / 1_000_000)),
                    writable: (file['pfi.fi_openflags'] & FWRITE) !== 0,
                };
            },
            Effect.asSome,
            Effect.catchReasons('PlatformError', { BadResource: () => Effect.succeedNone, NotFound: () => Effect.succeedNone }),
        );
        return {
            list: Effect.gen(function* () {
                const listed = yield* Effect.flatMap(
                    readTable,
                    Effect.forEach((record) => toEntry(record, 'list')),
                );
                const running = new Map((yield* readTable).map((record) => [record['kp_proc.p_pid'], startOf(record)]));
                return listed.filter(({ pid, started }) => running.get(pid) === DateTime.toEpochMillis(started));
            }),
            instance: read,
            verify: (process: Instance) => verify(process, 'verify'),
            watch: (pid: number) =>
                Stream.unwrap(
                    Effect.gen(function* () {
                        const replaced = `${module}/${pid}/exec`;
                        const exited = `${module}/${pid}/exit`;
                        const posted = yield* notifications.watch([replaced, exited]);
                        yield* notifications.relay(replaced, { _tag: 'Process', pid, events: ['DISPATCH_PROC_EXEC'] });
                        yield* notifications.relay(exited, { _tag: 'Process', pid, events: ['DISPATCH_PROC_EXIT'] });
                        const replacements = posted.pipe(
                            Stream.takeWhile((name) => name === replaced),
                            Stream.mapEffect(() => read(pid)),
                            Stream.catchReason('PlatformError', 'NotFound', () => Stream.empty),
                        );
                        return Stream.fromEffect(read(pid)).pipe(Stream.concat(replacements), Stream.changes);
                    }),
                ),
            invocation: Effect.fnUntraced(function* (process: Instance) {
                const called = call('invocation', functions.sysctl, process.pid);
                const argumentArea = yield* Ffi.readRows(1, sysctl(called, Int32Array.of(CTL_KERN, KERN_PROCARGS2, process.pid))).pipe(withVerifiedProcess(process, 'invocation'));
                const count = argumentArea.readInt32LE();
                const zero = argumentArea.indexOf(0, Int32Array.BYTES_PER_ELEMENT);
                const strings = argumentArea.toString('utf-8', Int32Array.BYTES_PER_ELEMENT + (Math.trunc((zero - Int32Array.BYTES_PER_ELEMENT) / BigUint64Array.BYTES_PER_ELEMENT) + 1) * BigUint64Array.BYTES_PER_ELEMENT).split('\0');
                yield* zero !== -1 && strings.at(-1) === '' && strings.length > count ? Effect.void : Effect.fail(Ffi.invalidError(called, `KERN_PROCARGS2 held ${strings.length - 1} strings for ${count} arguments`));
                const variables = strings.slice(count, -1);
                const end = variables.indexOf('');
                const environment = Record.fromEntries(Array.filterMap(variables.slice(0, end).toReversed(), (variable) => Result.liftPredicate(variable.indexOf('='), (equals) => equals > 0, Function.constVoid).pipe(Result.map((equals) => [variable.slice(0, equals), variable.slice(equals + 1)] as const))));
                return { executable: argumentArea.toString('utf-8', Int32Array.BYTES_PER_ELEMENT, zero), arguments: strings.slice(0, count), environment: end === -1 ? Option.none() : Option.some(environment) };
            }),
            workingDirectory: (process: Instance) => Effect.map(readInfo(process, 'workingDirectory', PROC_PIDVNODEPATHINFO, proc_vnodepathinfo.size), (info) => Ffi.decodeStruct(proc_vnodepathinfo.fields)(info)['pvi_cdir.vip_path']),
            architecture: Effect.fnUntraced(function* (process: Instance) {
                const { p_cputype, p_cpusubtype } = Ffi.decodeStruct(proc_archinfo.fields)(yield* readInfo(process, 'architecture', PROC_PIDARCHINFO, proc_archinfo.size));
                return yield* Effect.fromNullishOr(ffi.toString(functions.macho_arch_name_for_cpu_type(p_cputype, p_cpusubtype))).pipe(
                    Effect.mapError(() => Ffi.invalidError(call('architecture', functions.macho_arch_name_for_cpu_type, process.pid), `cpu type ${p_cputype} subtype ${p_cpusubtype} names no architecture`)),
                );
            }),
            taskInfo: (process: Instance) => Effect.map(readInfo(process, 'taskInfo', PROC_PIDTASKINFO, proc_taskinfo.size), (info) => ({ ...Ffi.decodeStruct(proc_taskinfo.fields)(info), ...Record.map(Ffi.decodeStruct(proc_taskinfo.units.bytes)(info), ByteSize.bytes) })),
            descriptorCount: (process: Instance) => listDescriptors(process, 'descriptorCount').pipe(withVerifiedProcess(process, 'descriptorCount'), Effect.map(Struct.get('length'))),
            openFiles: (process: Instance) =>
                listDescriptors(process, 'openFiles').pipe(
                    Effect.flatMap((listed) =>
                        Effect.forEach(
                            listed.filter(({ proc_fdtype }) => proc_fdtype === PROX_FDTYPE_VNODE),
                            ({ proc_fd }) => readFile(process, proc_fd),
                        ),
                    ),
                    withVerifiedProcess(process, 'openFiles'),
                    Effect.map(Array.getSomes),
                ),
            resourceUsage: Effect.fnUntraced(function* (process: Instance) {
                const usage = Buffer.alloc(rusage_info_v6.size);
                yield* checkErrno(call('resourceUsage', functions.proc_pid_rusage, process.pid), () => functions.proc_pid_rusage(process.pid, RUSAGE_INFO_V6, usage)).pipe(withVerifiedProcess(process, 'resourceUsage'));
                const { ri_flags, ...counts } = Ffi.decodeStruct(rusage_info_v6.fields)(usage);
                return {
                    ...counts,
                    ri_flags: Ffi.decodeFlags(sdk.enumerations.ri_flags, ri_flags),
                    ...Record.map(Ffi.decodeStruct(rusage_info_v6.units.mach_absolute_time)(usage), (ticks) => Duration.nanos((ticks * BigInt(numer)) / BigInt(denom))),
                    ...Record.map(Ffi.decodeStruct(rusage_info_v6.units.bytes)(usage), ByteSize.bytes),
                };
            }),
        };
    }),
}) {
    static readonly Instance = Instance;
    static readonly Entry = Entry;
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide([DarwinNotifications.layer, Ffi.layer]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRecords = Ffi.decodeStructs(sdk.structs.kinfo_proc);
const decodeDescriptors = Ffi.decodeStructs(sdk.structs.proc_fdinfo);
const decodeFile = Ffi.decodeStruct(sdk.structs.vnode_fdinfowithpath.fields);
const instanceOf = (record: ReturnType<typeof decodeRecords>[number]) => `${record['kp_proc.p_starttime.tv_sec']}`;
const startOf = (record: ReturnType<typeof decodeRecords>[number]) => Number(record['kp_proc.p_starttime.tv_sec']) * 1000 + Math.trunc(record['kp_proc.p_starttime.tv_usec'] / 1000);
const isUnread = (length: number, errno: number) => length <= 0 && errno !== 0;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Processes };
