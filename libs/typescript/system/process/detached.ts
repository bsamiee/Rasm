import { Array, Context, Duration, Effect, Equivalence, FileSystem, Option, Path, PlatformError, Predicate, Record, Redacted, Schema, Stream, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { type ChildProcess, type ChildProcessSpawner, CommandLine } from 'effect/process';
import { ProcessError } from '#/errors';
import { runProcess } from '#/run';
import { Supervision } from '#/supervision';

// --- [TYPES] ---------------------------------------------------------------------------

type Runner<E = PlatformError.PlatformError, R = ChildProcessSpawner.ChildProcessSpawner> = (argv: typeof DetachedProcess.Executable.Service, options: { readonly stdin: string }) => Effect.Effect<{ readonly exitCode: number; readonly stdout?: string; readonly stderr: string }, E, R>;

class DetachedProcess extends Schema.Class<DetachedProcess, { readonly brand: unique symbol }>('@rasm/process/detached/DetachedProcess')(Supervision.Worker) {
    static readonly Executable = Context.Reference<readonly [string, ...string[]]>('@rasm/process/detached/Executable', { defaultValue: () => ['node', decodeURIComponent(new URL(import.meta.resolve('#/supervisor.node')).pathname)] });

    // --- [RESERVATION]

    static readonly reserve = Effect.fn('DetachedProcess.reserve')(function* (directory: string) {
        const [fs, path, random] = yield* Effect.all([FileSystem.FileSystem, Path.Path, SecureRandom.SecureRandom]);
        const reservation = yield* Schema.decodeEffect(Supervision.Reservation)({ folder: path.join(directory, yield* random.uuidV7()) });
        yield* fs.makeDirectory(directory, { recursive: true });
        yield* fs.writeFileString(Supervision.files(reservation.folder).pending, '', { flag: 'wx' });
        return reservation;
    });

    static readonly pending = Effect.fnUntraced(function* ({ folder }: typeof Supervision.Reservation.Type) {
        const fs = yield* FileSystem.FileSystem;
        const { pending, reserved, receipt } = Supervision.files(folder);
        return (yield* fs.exists(pending)) || ((yield* fs.exists(receipt)) && (yield* fs.exists(reserved)));
    });

    static cancel(reservation: typeof Supervision.Reservation.Type) {
        return FileSystem.FileSystem.use((fs) =>
            fs.remove(Supervision.files(reservation.folder).pending).pipe(
                Effect.as(true),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.map(DetachedProcess.pending(reservation), (pending) => !pending)),
            ),
        );
    }

    // --- [LAUNCH]

    static readonly start = Effect.fn('DetachedProcess.start')(function* ({ command, args, options: { cwd, env, extendEnv, shell = false, additionalFds, stdin, stdout, stderr } }: ChildProcess.StandardCommand, destination: typeof Supervision.Request.cases.Start.Type.destination) {
        const streams = Record.filter({ stdin, stdout, stderr }, (config) => {
            const stream = Predicate.hasProperty(config, 'stream') ? config.stream : config;
            return stream !== undefined && stream !== 'pipe' && stream !== 'ignore';
        });
        const unsupported = Record.keys({ ...streams, ...additionalFds });
        yield* Array.isReadonlyArrayEmpty(unsupported) ? Effect.void : PlatformError.badArgument({ module: 'DetachedProcess', method: 'start', description: `Detached processes cannot use caller-owned streams or descriptors (${unsupported.join(', ')})` });
        const operands = args.map(reveal);
        const binary = shell === true ? '/bin/sh' : shell;
        return yield* send(
            Supervision.Request.cases.Start.make({
                ...(binary === false || binary === '' ? { command, args: operands } : { command: binary, args: ['-c', command, binary, ...operands] }),
                destination,
                cwd,
                env: UndefinedOr.map(env, (variables) => Record.map(variables, (word) => UndefinedOr.map(word, reveal) ?? null)),
                extendEnv: env === undefined || extendEnv === true,
            }),
        ).pipe(Effect.flatMap(decodeReceipt));
    });

    static readonly read = Effect.fn('DetachedProcess.read')(function* (folder: string) {
        const fs = yield* FileSystem.FileSystem;
        const child = yield* fs.readFileString(Supervision.files(folder).receipt).pipe(
            Effect.flatMap(decodeReceipt),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined),
        );
        const matches = child === undefined || child.folder === folder || (yield* Effect.zipWith(fs.realPath(folder), fs.realPath(child.folder), Equivalence.String));
        return matches ? Option.fromUndefinedOr(child) : yield* PlatformError.badArgument({ module: 'DetachedProcess', method: 'read', description: `Receipt in ${folder} belongs to ${child.folder}` });
    });

    // --- [OUTPUT]

    get stdout() {
        return Supervision.files(this.folder).stdout;
    }

    get stderr() {
        return Supervision.files(this.folder).stderr;
    }

    // --- [SUPERVISION]

    wait(): Effect.Effect<Option.Option<typeof Supervision.Exit.Type>, ProcessError | Schema.SchemaError | PlatformError.PlatformError, ChildProcessSpawner.ChildProcessSpawner>;
    wait(quiet: Duration.Duration | undefined): ReturnType<typeof waitFor>;
    wait(quiet?: Duration.Duration) {
        return waitFor(this, quiet);
    }

    signal(signal: ChildProcess.Signal) {
        return send(Supervision.Request.cases.Signal.make({ process: this, signal })).pipe(Effect.asVoid, Effect.withSpan('DetachedProcess.signal'));
    }

    stop<E, R>(options: Pick<ChildProcess.KillOptions, 'forceKillAfter'> | undefined, run: Runner<E, R>): Effect.Effect<void, ProcessError | Schema.SchemaError | E, R>;
    stop(options?: Pick<ChildProcess.KillOptions, 'forceKillAfter'>, run?: Runner): Effect.Effect<void, ProcessError | Schema.SchemaError | PlatformError.PlatformError, ChildProcessSpawner.ChildProcessSpawner>;
    stop<E, R>({ forceKillAfter = '5 seconds' }: Pick<ChildProcess.KillOptions, 'forceKillAfter'> = {}, run?: Runner<E, R>) {
        return send(Supervision.Request.cases.Stop.make({ process: this, grace: Duration.fromInputUnsafe(forceKillAfter) }), run).pipe(Effect.asVoid, Effect.withSpan('DetachedProcess.stop'));
    }

    release<E, R>(run: Runner<E, R>): Effect.Effect<void, ProcessError | Schema.SchemaError | E, R>;
    release(run?: Runner): Effect.Effect<void, ProcessError | Schema.SchemaError | PlatformError.PlatformError, ChildProcessSpawner.ChildProcessSpawner>;
    release<E, R>(run?: Runner<E, R>) {
        return send(Supervision.Request.cases.Release.make({ process: this }), run).pipe(Effect.asVoid, Effect.withSpan('DetachedProcess.release'));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const reveal = (word: CommandLine.Word) => (Redacted.isRedacted(word) ? Redacted.value(word) : word);

const encode = Schema.encodeEffect(Schema.fromJsonString(Supervision.Request));
const decodeReceipt = Schema.decodeEffect(Schema.fromJsonString(DetachedProcess));
const decodeOutcome = Schema.decodeEffect(Schema.fromJsonString(Schema.OptionFromNullOr(Schema.Union([Supervision.Exit, Supervision.Idle]))));

const send = Effect.fnUntraced(function* <E = never, R = never>(request: typeof Supervision.Request.Type, run?: Runner<E, R>) {
    const argv = yield* DetachedProcess.Executable;
    const stdin = yield* encode(request);
    const result = yield* run?.(argv, { stdin }) ?? runProcess(argv, { stdin: Stream.encodeText(Stream.succeed(stdin)) });
    const stdout = result.stdout ?? '';
    return 'exitCode' in result && result.exitCode !== 0 ? yield* ProcessError.of({ _tag: 'Exited', code: result.exitCode }, CommandLine.display(argv), undefined, { stdout, stderr: result.stderr }) : stdout;
});

const waitFor = (process: typeof Supervision.Worker.Type, quiet?: Duration.Duration) => send(Supervision.Request.cases.Wait.make({ process, quiet })).pipe(Effect.flatMap(decodeOutcome), Effect.withSpan('DetachedProcess.wait'));

// --- [EXPORTS] -------------------------------------------------------------------------

export { DetachedProcess };
