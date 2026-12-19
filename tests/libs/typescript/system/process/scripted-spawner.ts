import { Chunk, Effect, type PlatformError, Predicate, Ref, Sink, Stream } from 'effect';
import { type ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SUCCEEDED: ChildProcessSpawner.ExitStatus = { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const scriptedSpawner = (respond: (command: ChildProcess.Command) => Effect.Effect<{ readonly stdout?: string | Stream.Stream<Uint8Array> | undefined; readonly stderr?: string | undefined; readonly exitStatus?: ChildProcessSpawner.ExitStatus | undefined }, PlatformError.PlatformError> = () => Effect.succeed({})) =>
    Chunk.empty<ChildProcess.Command>().pipe(
        Ref.make,
        Effect.map((recorded) => ({
            commands: recorded.pipe(Ref.get, Effect.map(Chunk.toReadonlyArray)),
            service: ChildProcessSpawner.make((command) =>
                Ref.update(recorded, Chunk.append(command)).pipe(
                    Effect.andThen(() => respond(command)),
                    Effect.map(({ stdout = '', stderr = '', exitStatus = SUCCEEDED }) =>
                        ChildProcessSpawner.makeHandle({
                            pid: ChildProcessSpawner.ProcessId(1),
                            exitCode: Effect.die('exitCode was read in place of exitStatus'),
                            exitStatus: Effect.succeed(exitStatus),
                            isRunning: Effect.succeed(false),
                            kill: () => Effect.void,
                            stdin: Sink.drain,
                            stdout: Predicate.isString(stdout) ? Stream.make(stdout).pipe(Stream.encodeText) : stdout,
                            stderr: Stream.make(stderr).pipe(Stream.encodeText),
                            all: Stream.empty,
                            getInputFd: () => Sink.drain,
                            getOutputFd: () => Stream.empty,
                            unref: Effect.succeed(Effect.void),
                        }),
                    ),
                ),
            ),
        })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { scriptedSpawner };
