import { constants } from 'node:fs';
import process from 'node:process';
import { systemError } from '@rasm/errors/system-error';
import { ProcessTable } from '@rasm/process/table';
import { Array, Duration, Effect, Exit, Layer, Option, type PlatformError, String, Struct } from 'effect';
import { Processes } from '#/processes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const collect = <A>(processes: readonly (typeof Processes.Instance.Type)[], read: (process: typeof Processes.Instance.Type) => Effect.Effect<readonly A[], PlatformError.PlatformError>) =>
    Effect.forEach(processes, (running) => read(running).pipe(Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeed([]), PermissionDenied: () => Effect.succeed([]) }))).pipe(Effect.map(Array.flatten));

// --- [COMPOSITION] ---------------------------------------------------------------------

const table = ProcessTable.driver(
    Effect.gen(function* () {
        const kernel = yield* Processes;
        return {
            instance: (pid) =>
                kernel.instance(pid).pipe(
                    Effect.map(({ instance, stat }) => (stat === 'SZOMB' ? Option.none<string>() : Option.some(instance))),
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
            cpuTime: (processes) => collect(processes, (running) => Effect.map(kernel.resourceUsage(running), ({ ri_user_time, ri_system_time }) => [ri_user_time, ri_system_time])).pipe(Effect.map(Duration.ReducerSum.combineAll)),
            filesOpenForWrite: (processes, paths) =>
                collect(processes, (running) =>
                    Effect.map(kernel.openFiles(running), (files) => files.flatMap(({ writable, links, mode, path }) => (writable && links > 0 && (mode & constants.S_IFMT) === constants.S_IFREG && Option.isSome(path) && (paths?.has(path.value) ?? true) ? [{ pid: running.pid, path: path.value }] : []))),
                ),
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
