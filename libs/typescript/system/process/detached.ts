import { Array, Context, Duration, Effect, Equivalence, FileSystem, Option, PlatformError, Predicate, Record, Redacted, Schema, Stream, UndefinedOr } from 'effect';
import { type ChildProcess, type ChildProcessSpawner, CommandLine } from 'effect/process';
import { ProcessError } from '#/errors';
import { runProcess } from '#/run';
import { Supervision } from '#/supervision';

// --- [VALUES] --------------------------------------------------------------------------

const Executable = Context.Reference<readonly [string, ...string[]]>('@rasm/process/detached/Executable', { defaultValue: () => ['node', decodeURIComponent(new URL(import.meta.resolve('#/supervisor.node')).pathname)] });

// --- [TYPES] ---------------------------------------------------------------------------

interface StopOptions<E, R> extends Pick<ChildProcess.KillOptions, 'forceKillAfter'> {
    readonly run: (argv: typeof Executable.Service, options: { readonly stdin: string }) => Effect.Effect<{ readonly exitCode: number; readonly stdout?: string; readonly stderr: string }, E, R>;
}

class DetachedProcess extends Schema.Class<DetachedProcess, { readonly brand: unique symbol }>('@rasm/process/detached/DetachedProcess')(Supervision.cases.Wait.fields.process) {
    static executable(argv: typeof Executable.Service) {
        return Context.make(Executable, argv);
    }

    static readonly start = Effect.fn('DetachedProcess.start')(function* ({ command, args, options: { cwd, env, extendEnv, shell = false, additionalFds, stdin, stdout, stderr } }: ChildProcess.StandardCommand, folder: string) {
        const streams = Record.filter({ stdin, stdout, stderr }, (config) => {
            const stream = Predicate.hasProperty(config, 'stream') ? config.stream : config;
            return stream !== undefined && stream !== 'pipe' && stream !== 'ignore';
        });
        const unsupported = Record.keys({ ...streams, ...additionalFds });
        yield* Array.isReadonlyArrayEmpty(unsupported) ? Effect.void : PlatformError.badArgument({ module: 'DetachedProcess', method: 'start', description: `Detached processes cannot use caller-owned streams or descriptors (${unsupported.join(', ')})` });
        const operands = args.map(reveal);
        const binary = shell === true ? '/bin/sh' : shell;
        return yield* send({
            _tag: 'Start',
            ...(binary === false || binary === '' ? { command, args: operands } : { command: binary, args: ['-c', command, binary, ...operands] }),
            folder,
            cwd,
            env: UndefinedOr.map(env, (variables) => Record.map(variables, (word) => UndefinedOr.map(word, reveal) ?? null)),
            extendEnv: env === undefined || extendEnv === true,
        }).pipe(Effect.flatMap(decodeReceipt));
    });

    static readonly read = Effect.fn('DetachedProcess.read')(function* (folder: string) {
        const fs = yield* FileSystem.FileSystem;
        const child = yield* fs.readFileString(`${folder}/receipt`).pipe(
            Effect.flatMap(decodeReceipt),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined),
        );
        const matches = child === undefined || child.folder === folder || (yield* Effect.zipWith(fs.realPath(folder), fs.realPath(child.folder), Equivalence.String));
        return matches ? Option.fromUndefinedOr(child) : yield* PlatformError.badArgument({ module: 'DetachedProcess', method: 'read', description: `Receipt in ${folder} belongs to ${child.folder}` });
    });

    // --- [OUTPUT]

    get stdout() {
        return `${this.folder}/stdout`;
    }

    get stderr() {
        return `${this.folder}/stderr`;
    }

    // --- [SUPERVISION]

    wait() {
        return send({ _tag: 'Wait', process: this }).pipe(Effect.flatMap(decodeExit), Effect.withSpan('DetachedProcess.wait'));
    }

    signal(signal: ChildProcess.Signal) {
        return send({ _tag: 'Signal', process: this, signal }).pipe(Effect.asVoid, Effect.withSpan('DetachedProcess.signal'));
    }

    stop<E, R>(options: StopOptions<E, R>): Effect.Effect<void, ProcessError | Schema.SchemaError | E, R>;
    stop(options?: Pick<ChildProcess.KillOptions, 'forceKillAfter'>): Effect.Effect<void, ProcessError | Schema.SchemaError | PlatformError.PlatformError, ChildProcessSpawner.ChildProcessSpawner>;
    stop<E, R>({ forceKillAfter = '5 seconds', run }: Partial<StopOptions<E, R>> = {}) {
        const grace = Math.max(0, Duration.toMillis(forceKillAfter));
        return send({ _tag: 'Stop', process: this, ...(Number.isFinite(grace) && { grace }) }, run).pipe(Effect.asVoid, Effect.withSpan('DetachedProcess.stop'));
    }

    release() {
        return send({ _tag: 'Release', process: this }).pipe(Effect.asVoid, Effect.withSpan('DetachedProcess.release'));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const reveal = (word: CommandLine.Word) => (Redacted.isRedacted(word) ? Redacted.value(word) : word);
const encode = Schema.encodeEffect(Schema.fromJsonString(Supervision));
const decodeReceipt = Schema.decodeEffect(Schema.fromJsonString(DetachedProcess));
const decodeExit = Schema.decodeEffect(Schema.fromJsonString(Schema.OptionFromNullOr(Schema.Struct({ code: Schema.Int, end: Schema.DateTimeUtcFromMillis }))));
const send = Effect.fnUntraced(function* <E = never, R = never>(request: typeof Supervision.Type, run?: StopOptions<E, R>['run']) {
    const argv = yield* Executable;
    const stdin = yield* encode(request);
    const result = yield* run?.(argv, { stdin }) ?? runProcess(argv, { stdin: Stream.encodeText(Stream.succeed(stdin)) });
    const stdout = result.stdout ?? '';
    return 'exitCode' in result && result.exitCode !== 0 ? yield* ProcessError.of({ _tag: 'Exited', code: result.exitCode }, CommandLine.display(argv), undefined, { stdout, stderr: result.stderr }) : stdout;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { DetachedProcess };
