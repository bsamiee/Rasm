import { Context, Effect, Layer, Option, pipe, Predicate, Record, References, String, Tracer } from 'effect';
import { HttpTraceContext } from 'effect/http';
import { ChildProcess, ChildProcessSpawner, type CommandLine } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const node = Option.liftPredicate(globalThis, (host: object): host is { readonly process: { readonly getBuiltinModule: (id: 'node:tty') => { readonly isatty: (fd: number) => boolean } } } => Predicate.hasProperty(host, 'process'));
const isatty = (fd: number) => Option.exists(node, ({ process }) => process.getBuiltinModule('node:tty').isatty(fd));
const hasExternalAncestor = (span: Tracer.AnySpan): boolean => span._tag === 'ExternalSpan' || Option.exists(span.parent, hasExternalAncestor);

const traceEnv = Effect.all({ parent: Effect.serviceOption(Tracer.ParentSpan), tracer: Tracer.Tracer, baggage: HttpTraceContext.CurrentBaggage }).pipe(
    Effect.map(({ parent, tracer, baggage }) =>
        Record.getSomes({
            TRACEPARENT: parent.pipe(
                Option.filter((span) => !Context.get(span.annotations, Tracer.DisablePropagation) && (tracer !== Tracer.nativeTracer || hasExternalAncestor(span))),
                Option.map(({ traceId, spanId, sampled }) => `00-${traceId.padStart(32, '0')}-${spanId}-${sampled ? '01' : '00'}`),
            ),
            BAGGAGE: Option.liftPredicate(HttpTraceContext.baggageToHeader(baggage), String.isNonEmpty),
        }),
    ),
    Effect.when(Effect.zipWith(References.TracerEnabled, Tracer.DisablePropagation, (enabled, disabled) => enabled && !disabled)),
    Effect.map(Option.getOrElse(Record.empty<string, string>)),
);

const configure = (command: ChildProcess.Command, defaults: ChildProcess.CommandOptions, traced: Record.ReadonlyRecord<string, string>, piped = false): ChildProcess.Command =>
    ChildProcess.isPipedCommand(command)
        ? ChildProcess.pipeTo(configure(command.left, defaults, traced, piped), configure(command.right, defaults, traced, command.options.to === undefined || ChildProcess.parseFdName(command.options.to) === undefined), command.options)
        : pipe({ ...defaults, ...command.options }, (options) =>
              ChildProcess.make(command.command, command.args, {
                  ...options,
                  ...(options.detached === undefined && !piped && pipe(Predicate.hasProperty(options.stdin, 'stream') ? options.stdin.stream : options.stdin, (stdin) => (stdin === 'inherit' ? isatty(0) : Predicate.isNumber(stdin) && isatty(stdin))) && { detached: false }),
                  ...(!Record.isEmptyReadonlyRecord(traced) && (options.extendEnv ?? options.env === undefined) && { extendEnv: true, env: { ...traced, ...options.env } }),
              }),
          );

const spawn = Object.assign(
    (target: readonly [program: string, ...args: readonly CommandLine.Word[]] | ChildProcess.Command, options: ChildProcess.CommandOptions = {}) =>
        Effect.flatMap(traceEnv, (traced) => configure(ChildProcess.isCommand(target) ? target : ChildProcess.make(target[0], target.slice(1), { ...options, extendEnv: options.extendEnv ?? true }), options, traced)),
    {
        layer: Layer.effect(
            ChildProcessSpawner.ChildProcessSpawner,
            ChildProcessSpawner.ChildProcessSpawner.useSync((spawner) => ChildProcessSpawner.make((command) => Effect.flatMap(traceEnv, (traced) => spawner.spawn(configure(command, {}, traced))))),
        ),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { spawn };
