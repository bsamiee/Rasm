import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import { Array, ByteSize, Context, DateTime, Duration, Effect, Function, Layer, Option, type PlatformError, Record, Result, Schedule, Schema, Stream, String, Struct } from 'effect';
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
                const called = call(method, functions.sysctl, pid);
                return sysctl(
                    called,
                    Int32Array.of(CTL_KERN, KERN_PROC, KERN_PROC_PID, pid),
                )(record).pipe(
                    Effect.filterOrFail(
                        (length) => length === 0 || length === record.length,
                        (length) => Ffi.invalidError(called, `wrote ${length} of ${record.length} bytes`),
                    ),
                    Effect.map((length) => (length === 0 ? Option.none() : Option.some(decodeRecord(record)))),
                );
            });
        const list = call('list', functions.sysctl);
        const readTable = Ffi.readRows(kinfo_proc.size, sysctl(list, Int32Array.of(CTL_KERN, KERN_PROC, KERN_PROC_ALL)), list);
        const toEntry = Effect.fnUntraced(function* (record: ReturnType<typeof decodeRecords>[number], method: string) {
            const pid = record['kp_proc.p_pid'];
            const path = Buffer.alloc(PROC_PIDPATHINFO_MAXSIZE);
            const pathLength = yield* checkErrno(
                call(method, functions.proc_pidpath, pid),
                () => functions.proc_pidpath(pid, path, path.length),
                (length, errno) => length <= 0 && ![0, constants.errno.ENOENT, constants.errno.ESRCH].includes(errno),
            );
            const started = startOf(record);
            return {
                pid,
                instance: started.toString(),
                started: DateTime.makeUnsafe(Number(started / 1000n)),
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
                    Option.exists((record) => startOf(record).toString() === instance),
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

        const readInfo = Effect.fnUntraced(function* <Fields extends Parameters<typeof Ffi.decodeStruct>[0]>(process: Instance, method: string, flavor: number, { size, fields }: Parameters<typeof Ffi.decodeStructs<Fields>>[0]) {
            const info = Buffer.alloc(size);
            const called = call(method, functions.proc_pidinfo, process.pid);
            const length = yield* checkErrno(called, () => functions.proc_pidinfo(process.pid, flavor, 0n, info, size), isUnread).pipe(withVerifiedProcess(process, method));
            return yield* length === size ? Effect.succeed(Ffi.decodeStruct(fields)(info)) : Effect.fail(Ffi.invalidError(called, `wrote ${length} of ${size} bytes`));
        });
        const task = { size: proc_taskinfo.size, fields: { ...proc_taskinfo.fields, ...proc_taskinfo.units.bytes } };
        const listDescriptors = ({ pid }: Instance, method: string) => {
            const called = call(method, functions.proc_pidinfo, pid);
            return Ffi.readRows(proc_fdinfo.size, (area) => checkErrno(called, () => functions.proc_pidinfo(pid, PROC_PIDLISTFDS, 0n, area, area?.length ?? 0), isUnread), called).pipe(Effect.map(decodeDescriptors));
        };
        const readFile = Effect.fnUntraced(
            function* ({ pid }: Instance, descriptor: number) {
                const info = Buffer.alloc(vnode_fdinfowithpath.size);
                const called = call('openFiles', functions.proc_pidfdinfo, pid);
                yield* checkErrno(called, () => functions.proc_pidfdinfo(pid, descriptor, PROC_PIDFDVNODEPATHINFO, info, info.length), isUnread).pipe(
                    Effect.filterOrFail(
                        (length) => length === info.length,
                        (length) => Ffi.invalidError(called, `descriptor ${descriptor} wrote ${length} of ${info.length} bytes`),
                    ),
                );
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
                const listed = yield* Effect.forEach(decodeRecords(yield* readTable), (record) => toEntry(record, 'list'));
                const running = new Map(decodeStarts(yield* readTable).map((record) => [record['kp_proc.p_pid'], startOf(record).toString()]));
                return listed.filter(({ pid, instance }) => running.get(pid) === instance);
            }),
            instance: read,
            verify: (process: Instance) => verify(process, 'verify'),
            watch: (pid: number) =>
                Stream.unwrap(
                    Effect.gen(function* () {
                        const changed = `${module}/${pid}`;
                        const posted = yield* notifications.watch([changed]);
                        yield* notifications.relay(changed, { _tag: 'Process', pid, events: ['DISPATCH_PROC_EXEC', 'DISPATCH_PROC_EXIT'] });
                        const first = yield* read(pid);
                        const updates = posted.pipe(
                            Stream.merge(Stream.fromSchedule(Schedule.spaced('1 second')), { haltStrategy: 'left' }),
                            Stream.mapEffect(() => read(pid)),
                            Stream.catchReason('PlatformError', 'NotFound', () => Stream.empty),
                        );
                        return Stream.make(first).pipe(
                            Stream.concat(updates),
                            Stream.takeWhile(({ instance, stat }) => instance === first.instance && stat !== 'SZOMB'),
                            Stream.changesWith((previous, current) => Option.getOrUndefined(previous.executable) === Option.getOrUndefined(current.executable) && previous.comm === current.comm),
                        );
                    }),
                ),
            invocation: Effect.fnUntraced(function* (process: Instance) {
                const called = call('invocation', functions.sysctl, process.pid);
                const area = yield* Ffi.readRows(1, sysctl(called, Int32Array.of(CTL_KERN, KERN_PROCARGS2, process.pid)), called).pipe(withVerifiedProcess(process, 'invocation'));
                const header = Int32Array.BYTES_PER_ELEMENT;
                const alignment = BigUint64Array.BYTES_PER_ELEMENT;
                const zero = area.indexOf(0, header);
                const start = header + Math.ceil((zero + 1 - header) / alignment) * alignment;
                yield* zero >= header && start <= area.length ? Effect.void : Effect.fail(Ffi.invalidError(called, `KERN_PROCARGS2 held no complete executable in ${area.length} bytes`));
                const count = area.readInt32LE();
                const ends = Array.unfold({ from: start, remaining: count }, ({ from, remaining }) =>
                    remaining > 0
                        ? Option.map(
                              Option.liftPredicate(area.indexOf(0, from), (end) => end >= 0),
                              (end) => [end, { from: end + 1, remaining: remaining - 1 }] as const,
                          )
                        : Option.none(),
                );
                yield* ends.length === count ? Effect.void : Effect.fail(Ffi.invalidError(called, `KERN_PROCARGS2 held ${ends.length} strings for ${count} arguments`));
                const offset = (index: number) => (ends[index - 1] ?? start - 1) + 1;
                return {
                    executable: area.toString('utf-8', header, zero),
                    arguments: ends.map((end, index) => area.toString('utf-8', offset(index), end)),
                    get environment() {
                        const from = offset(count);
                        const end = area.indexOf('\0\0', from - 1);
                        return end === -1
                            ? Option.none()
                            : Option.some(
                                  Record.fromEntries(
                                      Array.filterMap(area.toString('utf-8', from, end).split('\0').toReversed(), (variable) => Result.liftPredicate(variable.indexOf('='), (equals) => equals > 0, Function.constVoid).pipe(Result.map((equals) => [variable.slice(0, equals), variable.slice(equals + 1)] as const))),
                                  ),
                              );
                    },
                };
            }),
            workingDirectory: (process: Instance) => Effect.map(readInfo(process, 'workingDirectory', PROC_PIDVNODEPATHINFO, proc_vnodepathinfo), Struct.get('pvi_cdir.vip_path')),
            architecture: Effect.fnUntraced(function* (process: Instance) {
                const { p_cputype, p_cpusubtype } = yield* readInfo(process, 'architecture', PROC_PIDARCHINFO, proc_archinfo);
                return yield* Effect.fromNullishOr(ffi.toString(functions.macho_arch_name_for_cpu_type(p_cputype, p_cpusubtype))).pipe(
                    Effect.mapError(() => Ffi.invalidError(call('architecture', functions.macho_arch_name_for_cpu_type, process.pid), `cpu type ${p_cputype} subtype ${p_cpusubtype} names no architecture`)),
                );
            }),
            taskInfo: (process: Instance) => Effect.map(readInfo(process, 'taskInfo', PROC_PIDTASKINFO, task), (info) => ({ ...info, ...Record.map(Struct.pick(info, Struct.keys(proc_taskinfo.units.bytes)), ByteSize.bytes) })),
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

const decodeRecord = Ffi.decodeStruct(sdk.structs.kinfo_proc.fields);
const decodeRecords = Ffi.decodeStructs(sdk.structs.kinfo_proc);
const decodeStarts = Ffi.decodeStructs({ size: sdk.structs.kinfo_proc.size, fields: Struct.pick(sdk.structs.kinfo_proc.fields, ['kp_proc.p_pid', 'kp_proc.p_starttime.tv_sec', 'kp_proc.p_starttime.tv_usec']) });
const decodeDescriptors = Ffi.decodeStructs(sdk.structs.proc_fdinfo);
const decodeFile = Ffi.decodeStruct(sdk.structs.vnode_fdinfowithpath.fields);
const startOf = (record: ReturnType<typeof decodeStarts>[number]) => record['kp_proc.p_starttime.tv_sec'] * 1_000_000n + BigInt(record['kp_proc.p_starttime.tv_usec']);
const isUnread = (length: number, errno: number) => length <= 0 && errno !== 0;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Processes };
