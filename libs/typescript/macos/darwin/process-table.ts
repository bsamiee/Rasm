import { constants } from 'node:fs';
import process from 'node:process';
import { systemError } from '@rasm/errors/system-error';
import { ProcessTable } from '@rasm/process/table';
import { Array, Duration, Effect, Exit, flow, Layer, Option, type PlatformError, String, Struct } from 'effect';
import { Processes } from '#/processes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const unlessGone = <A, R>(read: Effect.Effect<A, PlatformError.PlatformError, R>) => Effect.asSome(read).pipe(Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeedNone, PermissionDenied: () => Effect.succeedNone }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const table = ProcessTable.driver(
    Effect.gen(function* () {
        const kernel = yield* Processes;
        return {
            instance: (pid) =>
                kernel.instance(pid).pipe(
                    Effect.map(Struct.get('instance')),
                    Effect.asSome,
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                ),
            processes: Effect.flatMap(
                kernel.list,
                Effect.forEach((entry) =>
                    Effect.map(Effect.option(kernel.invocation(entry)), (invoked) => ({
                        ...Struct.pick(entry, ['pid', 'instance', 'started']),
                        parentPid: entry.ppid,
                        commandLine: invoked.pipe(
                            Option.map((invocation) => invocation.arguments.join(' ')),
                            Option.filter(String.isNonEmpty),
                            Option.orElse(() => entry.executable),
                            Option.getOrElse(() => entry.comm),
                        ),
                    })),
                ),
            ),
            cpuTime: flow(
                Effect.forEach((running) => unlessGone(kernel.resourceUsage(running))),
                Effect.map((usages) => Duration.ReducerSum.combineAll(Array.getSomes(usages).flatMap(({ ri_user_time, ri_system_time }) => [ri_user_time, ri_system_time]))),
            ),
            filesOpenForWrite: (processes, paths) =>
                Effect.forEach(processes, (running) =>
                    Effect.map(unlessGone(kernel.openFiles(running)), (opened) =>
                        Option.getOrElse(opened, () => [])
                            .filter(({ writable, links, mode }) => writable && links > 0 && (mode & constants.S_IFMT) === constants.S_IFREG)
                            .flatMap(({ path }) => Option.toArray(Option.filter(path, (file) => paths?.has(file) ?? true)).map((file) => ({ pid: running.pid, path: file }))),
                    ),
                ).pipe(Effect.map(Array.flatten)),
            signal: (processes, signal) =>
                Effect.forEach(processes, (running) =>
                    kernel.verify(running).pipe(
                        Effect.andThen(Effect.try({ try: () => process.kill(running.pid, signal), catch: systemError({ module: ProcessTable.key, method: 'signal', syscall: 'kill', pathOrDescriptor: running.pid }) })),
                        Effect.catchReason('PlatformError', 'NotFound', () => Effect.void),
                        Effect.exit,
                    ),
                ).pipe(Effect.flatMap(Exit.asVoidAll)),
        };
    }),
);

const DarwinProcessTable = { layerNoDeps: table, layer: table.pipe(Layer.provide(Processes.layer)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinProcessTable };
