import { createRequire } from 'node:module';
import { layer } from '@effect/platform-node/NodeServices';
import { HostError } from '@rasm/object-model/host-object';
import { DebugSession, Scope as DebugScope, ExitedEvent, Handles, InitializedEvent, OutputEvent, Response, Source, StackFrame, StoppedEvent, TerminatedEvent, Thread } from '@vscode/debugadapter';
import type { DebugProtocol } from '@vscode/debugprotocol';
import { parse } from 'acorn-loose';
import { base, simple } from 'acorn-walk';
import { Array, Cause, Config, Context, Data, Deferred, Effect, Exit, FileSystem, Function, Layer, Logger, ManagedRuntime, Option, Order, Path, Predicate, Queue, Record, Ref, Result, Schema, Scope, Stream, Struct } from 'effect';
import { lower, originalLine } from '#/lowering.node';

// --- [TYPES] ---------------------------------------------------------------------------

interface Handler {
    readonly handleDebugProtocolMessage: (reason: number, message: unknown) => boolean;
}
interface Placed {
    readonly '@file': string;
    readonly '@line': number;
    readonly '@enabled': true;
    readonly '#value'?: string;
    readonly '@hits'?: number;
    readonly '@count'?: 0;
}
interface Placement {
    readonly '@engine': string;
    readonly '@flags': number;
    readonly breakpoint: readonly Placed[];
}
interface Lines {
    readonly host: (line: number) => Option.Option<number>;
    readonly source: (host: number) => number;
}
interface State {
    readonly host: Option.Option<{ readonly specifier: string; readonly engine: string }>;
    readonly start: number;
    readonly breakpoints: Record.ReadonlyRecord<string, readonly (typeof Requested.Type & { readonly id: number })[]>;
    readonly issued: number;
    readonly maps: Record.ReadonlyRecord<string, Lines>;
    readonly caught: boolean;
    readonly frames: number;
    readonly bound: Record.ReadonlyRecord<string, ReadonlySet<string>>;
    readonly stop: Stop;
    readonly error: Option.Option<{ readonly id: string; readonly text: string }>;
}
interface Modules {
    readonly 'ESDCore.js': {
        readonly RegisterConnectionHandler: (handler: Handler) => void;
        readonly UnregisterConnectionHandler: (handler: Handler) => void;
        readonly ResolveApplicationSpecifier: (partial: string) => string;
        readonly IsApplicationRunning: (specifier: string) => boolean;
    };
    readonly 'ESTK3DebuggingProtocol.js': {
        readonly Connect: (specifier: string, timeout: number) => Promise<unknown>;
        readonly SetBreakpoints: (specifier: string, placement: Placement) => Promise<void>;
        readonly GetBreakpoints: (specifier: string, engine: string) => Promise<unknown>;
        readonly GetOrSetFrame: (specifier: string, engine: string, get: boolean, frame: number) => Promise<unknown>;
        readonly GetProperties: (specifier: string, engine: string, options: { readonly object: string; readonly all: boolean; readonly max: number }) => Promise<unknown>;
        readonly SendDebugCommand: (specifier: string, engine: string, command: Command, options: { readonly breakpoints?: Placement; readonly shutdown?: boolean }) => Promise<void>;
        readonly Eval: (specifier: string, engine: string, options: { readonly source: string; readonly debug: number; readonly file?: string; readonly breakpoints?: Placement }) => Promise<unknown>;
        readonly DeliverDirectMessage: (listener: Listener, xml: string) => void;
    };
}
type Listener = Record<'OnESTKBreak' | 'OnESTKPrint' | 'OnESTKExit' | 'OnESTKEngineName' | 'OnESTKLaunchConnectRequest' | 'OnESTKBreakConnectRequest', (body: unknown) => void>;
type Command = 'continue' | 'break' | 'halt' | 'stepover' | 'stepinto' | 'stepout';
type Stop = 'entry' | 'breakpoint' | 'step' | 'pause';
type HostMessage = Data.TaggedEnum<{ Break: { readonly body: unknown }; Print: { readonly body: unknown }; Renamed: { readonly body: unknown }; Ended: { readonly program: string; readonly result: typeof Evaluated.Type | undefined } }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const THREAD = 1;
const CAUGHT = 'caught';
const UNCAUGHT_ONLY = 1024;
const CONNECT_SECONDS = 60;
const PAGE = 100;
const SCOPES = { Local: '', Global: '$.global' } as const;
const PLAIN = new Set(['undefined', 'null', 'boolean', 'number', 'string', 'Function']);
const MEMBERS = {
    'ESDCore.js': ['RegisterConnectionHandler', 'UnregisterConnectionHandler', 'ResolveApplicationSpecifier', 'IsApplicationRunning'],
    'ESTK3DebuggingProtocol.js': ['Connect', 'SetBreakpoints', 'GetBreakpoints', 'GetOrSetFrame', 'GetProperties', 'SendDebugCommand', 'Eval', 'DeliverDirectMessage'],
} as const satisfies { readonly [K in keyof Modules]: readonly (keyof Modules[K])[] };
const RESUMES = { continue: ['continue', 'breakpoint'], next: ['stepover', 'step'], stepIn: ['stepinto', 'step'], stepOut: ['stepout', 'step'], pause: ['break', 'pause'] } as const satisfies Record.ReadonlyRecord<string, readonly [Command, Stop]>;

// --- [MODELS] --------------------------------------------------------------------------

const HostMessage = Data.taggedEnum<HostMessage>();
const many = <S extends Schema.Top>(item: S) => Schema.optionalKey(Schema.Union([Schema.Array(item), item]));
const Scalar = Schema.Union([Schema.String, Schema.Finite, Schema.Boolean]);
const declares = <K extends keyof Modules>(file: K, module: unknown): module is Modules[K] => Predicate.isObject(module) && MEMBERS[file].every((member) => Predicate.isFunction(Reflect.get(module, member)));
const Sent = Schema.Struct({ sender: Schema.String, body: Schema.String });
const Engines = Schema.Struct({ engines: Schema.Struct({ engine: many(Schema.Struct({ '@name': Scalar })) }) });
const Held = Schema.Struct({ breakpoints: Schema.Struct({ breakpoint: many(Schema.Struct({ '@file': Scalar, '@line': Schema.Finite })) }) });
const Stopped = Schema.Struct({ stack: Schema.Struct({ frameinfo: many(Scalar) }), error: Schema.optionalKey(Schema.Struct({ '#value': Scalar, '@id': Schema.optionalKey(Scalar) })) });
const Printed = Schema.Struct({ '#value': Schema.optionalKey(Scalar) });
const Renamed = Schema.Struct({ '@old': Schema.optionalKey(Scalar), '@new': Schema.optionalKey(Scalar) });
const Located = Schema.Struct({ '@type': Schema.String, '@file': Schema.optionalKey(Scalar), '@line': Schema.optionalKey(Schema.Finite), '@name': Schema.optionalKey(Scalar), source: Schema.optionalKey(Scalar) });
const Property = Schema.Struct({ '@name': Schema.String, '@type': Schema.String, '#value': Schema.optionalKey(Schema.String), '@readonly': Schema.optionalKey(Schema.String) });
const Properties = Schema.Struct({ property: many(Property) });
const Evaluated = Schema.Union([Schema.Struct({ value: Schema.Struct({ '#value': Schema.optionalKey(Scalar), '@type': Schema.String }) }), Schema.Struct({ error: Schema.Struct({ '#value': Scalar, '@line': Schema.optionalKey(Schema.Finite) }) })]);
const Requested = Schema.Struct({ line: Schema.Int, condition: Schema.optionalKey(Schema.String), hitCondition: Schema.optionalKey(Schema.FiniteFromString.check(Schema.isInt())), logMessage: Schema.optionalKey(Schema.String) });
const Arguments = {
    initialize: Schema.Struct({ linesStartAt1: Schema.optionalKey(Schema.Boolean) }),
    attach: Schema.Struct({ specifier: Schema.String, engine: Schema.optionalKey(Schema.String) }),
    launch: Schema.Struct({ program: Schema.String, specifier: Schema.String, engine: Schema.optionalKey(Schema.String), stopOnEntry: Schema.optionalKey(Schema.Boolean) }),
    setBreakpoints: Schema.Struct({ source: Schema.Struct({ path: Schema.String }), breakpoints: Schema.Array(Requested).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
    setExceptionBreakpoints: Schema.Struct({ filters: Schema.Array(Schema.String) }),
    stackTrace: Schema.Struct({ startFrame: Schema.optionalKey(Schema.Int), levels: Schema.optionalKey(Schema.Int) }),
    scopes: Schema.Struct({ frameId: Schema.Int }),
    variables: Schema.Struct({ variablesReference: Schema.Int }),
    setVariable: Schema.Struct({ variablesReference: Schema.Int, name: Schema.String, value: Schema.String }),
    evaluate: Schema.Struct({ expression: Schema.String, frameId: Schema.optionalKey(Schema.Int) }),
    source: Schema.Struct({ sourceReference: Schema.Int }),
    disconnect: Schema.Struct({ terminateDebuggee: Schema.optionalKey(Schema.Boolean) }),
};

// --- [SERVICES] ------------------------------------------------------------------------

class Client extends Context.Service<Client, { readonly emit: (event: DebugProtocol.Event) => void }>()('@rasm/extendscript/debug-adapter.node/Client') {}

class Engine extends Context.Service<Engine>()('@rasm/extendscript/debug-adapter.node/Engine', {
    make: Effect.gen(function* () {
        const [path, folder] = yield* Effect.all([Path.Path, Config.String('EXTENDSCRIPT_DEBUG')]);
        const required = createRequire(import.meta.url);
        const load = <K extends keyof Modules>(file: K) => {
            const refused = HostError.refused(`Adobe's ExtendScript debugger core ${file} under ${folder}`);
            return Effect.try({ try: (): unknown => required(path.join(folder, 'extension', 'dist', 'core', file)), catch: refused }).pipe(Effect.filterOrFail((module) => declares(file, module), refused));
        };
        const [core, protocol, messages] = yield* Effect.all([load('ESDCore.js'), load('ESTK3DebuggingProtocol.js'), Queue.unbounded<HostMessage>()]);
        const [state, scope] = [Ref.makeUnsafe<State>({ host: Option.none(), start: 1, breakpoints: Record.empty(), issued: 0, maps: Record.empty(), caught: false, frames: 0, bound: Record.empty(), stop: 'breakpoint', error: Option.none() }), Scope.makeUnsafe()];
        const listener: Listener = {
            OnESTKBreak: (body) => {
                Queue.offerUnsafe(messages, HostMessage.Break({ body }));
            },
            OnESTKPrint: (body) => {
                Queue.offerUnsafe(messages, HostMessage.Print({ body }));
            },
            OnESTKEngineName: (body) => {
                Queue.offerUnsafe(messages, HostMessage.Renamed({ body }));
            },
            OnESTKExit: Function.constVoid,
            OnESTKLaunchConnectRequest: Function.constVoid,
            OnESTKBreakConnectRequest: Function.constVoid,
        };
        const handler: Handler = {
            handleDebugProtocolMessage: (_, message) => {
                Option.match(
                    Option.filter(Schema.decodeUnknownOption(Sent)(message), ({ sender }) => Option.exists(Ref.getUnsafe(state).host, ({ specifier }) => sender.split('#')[0] === specifier)),
                    { onNone: Function.constVoid, onSome: ({ body }) => protocol.DeliverDirectMessage(listener, body) },
                );
                return true;
            },
        };
        yield* Effect.acquireRelease(Effect.try({ try: () => core.RegisterConnectionHandler(handler), catch: HostError.refused(`Adobe's ExtendScript debugger core under ${folder}`) }), () => Effect.sync(() => core.UnregisterConnectionHandler(handler))).pipe(Scope.provide(scope));
        return { core, protocol, messages, state, scope, configured: Deferred.makeUnsafe<void>(), variables: new Handles<{ readonly frame: number | undefined; readonly object: string }>(), sources: new Handles<string>() };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const text = (value: typeof Scalar.Type | undefined) => (value === undefined ? '' : String(value));
const bound = (source: string): ReadonlySet<string> => {
    const names = new Set<string>();
    simple(
        parse(source, { ecmaVersion: 'latest' }),
        {
            Pattern: (node) => {
                if (node.type === 'Identifier') {
                    names.add(node.name);
                }
            },
            FunctionDeclaration: ({ id }) => {
                if (id !== null) {
                    names.add(id.name);
                }
            },
        },
        { ...base, Function: Function.constVoid },
    );
    return names;
};
const member = (object: string, name: string) => (object === SCOPES.Local ? name : `${object}[${JSON.stringify(name)}]`);
const call = <A>(subject: string, run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: HostError.refused(subject) });
const logged = (message: string) =>
    `$.writeln(${message
        .split(/\{(?<expression>[^{}]*)\}/u)
        .map((part, index) => (index % 2 === 0 ? JSON.stringify(part) : `(${part})`))
        .join(' + ')})`;
const condition = ({ condition: test, logMessage }: typeof Requested.Type) =>
    Option.match(Option.fromUndefinedOr(logMessage), {
        onNone: () => Option.fromUndefinedOr(test),
        onSome: (message) => Option.some(Option.match(Option.fromUndefinedOr(test), { onNone: () => `(${logged(message)}, false)`, onSome: (held) => `(${held}) && (${logged(message)}, false)` })),
    });
const hostLine = ({ maps, start }: State, file: string, line: number) => Option.match(Record.get(maps, file), { onNone: () => Option.some(line - start + 1), onSome: (mapped) => mapped.host(line - start + 1) });
const clientLine = ({ maps, start }: State, file: string, host: number) => Option.match(Record.get(maps, file), { onNone: () => host, onSome: (mapped) => mapped.source(host) }) - 1 + start;
const place = (held: State, file: string) => (each: typeof Requested.Type) =>
    Result.fromOption(
        Option.map(hostLine(held, file, each.line), (line): Placed => ({ '@file': file, '@line': line, '@enabled': true, ...Option.match(condition(each), { onNone: () => ({}), onSome: (value) => ({ '#value': value }) }), ...(each.hitCondition === undefined ? {} : { '@hits': each.hitCondition, '@count': 0 }) })),
        () => undefined,
    );
const placement = (held: State, engine: string): Placement => ({ '@engine': engine, '@flags': held.caught ? 0 : UNCAUGHT_ONLY, breakpoint: Record.collect(held.breakpoints, (file, requested) => Array.filterMap(requested, place(held, file))).flat() });
const lines = (code: string, map: string | undefined) =>
    Option.match(Option.fromUndefinedOr(map), {
        onNone: () => Effect.succeed<Lines>({ host: Option.some, source: Function.identity }),
        onSome: (held) =>
            Effect.map(originalLine(held), (original): Lines => {
                const pairs = Array.sort(
                    Array.filterMap(Array.range(1, code.split('\n').length), (host) =>
                        Result.fromOption(
                            Option.map(original(host), (line) => ({ host, line })),
                            () => undefined,
                        ),
                    ),
                    Order.Struct({ line: Order.Number, host: Order.Number }),
                );
                return {
                    host: (line) =>
                        Option.map(
                            Array.findFirst(pairs, (pair) => pair.line >= line),
                            Struct.get('host'),
                        ),
                    source: (host) => Option.getOrElse(original(host), () => host),
                };
            }),
    });
const attached = Effect.gen(function* () {
    const { state } = yield* Engine;
    const { host } = yield* Ref.get(state);
    return yield* Effect.fromOption(host, () => HostError.of({ _tag: 'Unavailable' }, 'ExtendScript engine of this session')());
});
const submit = Effect.gen(function* () {
    const [{ protocol, state }, { specifier, engine }] = yield* Effect.all([Engine, attached]);
    const held = yield* Ref.get(state);
    return yield* call(`breakpoints of ${specifier}`, () => protocol.SetBreakpoints(specifier, placement(held, engine)));
});
const resume = Effect.fnUntraced(function* (command: Command, stop: Stop) {
    const [{ protocol, state, variables, sources }, { specifier, engine }] = yield* Effect.all([Engine, attached]);
    const held = yield* Ref.updateAndGet(state, Struct.evolve({ stop: (): Stop => stop, frames: () => 0, bound: () => Record.empty(), error: () => Option.none() }));
    yield* Effect.sync(() => {
        variables.reset();
        sources.reset();
    });
    return yield* call(`${command} in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, command, { breakpoints: placement(held, engine) }));
});
const select = Effect.fnUntraced(function* (frame: number) {
    const [{ protocol }, { specifier, engine }] = yield* Effect.all([Engine, attached]);
    return yield* call(`frame ${frame} of ${specifier}`, () => protocol.GetOrSetFrame(specifier, engine, false, frame)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Located)));
});
const evaluated = Effect.fnUntraced(function* (expression: string) {
    const [{ protocol }, { specifier, engine }] = yield* Effect.all([Engine, attached]);
    const result = yield* call(`evaluation in ${specifier}`, () => protocol.Eval(specifier, engine, { source: expression, debug: 0 })).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Evaluated)));
    return 'error' in result ? yield* HostError.thrown(`${expression}: ${text(result.error['#value'])}`, Option.fromUndefinedOr(result.error['@line']))() : { value: text(result.value['#value']), type: result.value['@type'] };
});
const described = Effect.fnUntraced(function* (frame: number | undefined, object: string, value: string, type: string) {
    const { variables } = yield* Engine;
    return { value, type, variablesReference: PLAIN.has(type) ? 0 : variables.create({ frame, object }) };
});
const referenced = Effect.fnUntraced(function* (variablesReference: number) {
    const { variables } = yield* Engine;
    const held = yield* Effect.fromOption(Option.fromUndefinedOr(variables.get(variablesReference)), HostError.of({ _tag: 'Unavailable' }, `variables reference ${variablesReference} at this stop`));
    yield* Effect.transposeOption(Option.map(Option.fromUndefinedOr(held.frame), select));
    return held;
});
const connect = Effect.fnUntraced(function* (requested: string, engine: string | undefined) {
    const [{ core, protocol, state, configured }, { emit }] = yield* Effect.all([Engine, Client]);
    const specifier = yield* Effect.try({ try: () => core.ResolveApplicationSpecifier(requested), catch: HostError.refused(`application specifier ${requested}`) });
    yield* Effect.filterOrFail(
        Effect.sync(() => core.IsApplicationRunning(specifier)),
        Predicate.isTruthy,
        () => HostError.of({ _tag: 'Unavailable' }, `running instance of ${specifier}`)(),
    );
    const { engines } = yield* call(`connection to ${specifier}`, () => protocol.Connect(specifier, CONNECT_SECONDS)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Engines)));
    const names = Array.map(Array.ensure(engines.engine ?? []), (each) => text(each['@name']));
    const chosen = yield* Effect.fromOption(
        engine === undefined ? Option.filter(Array.head(names), () => names.length === 1) : Option.liftPredicate(engine, (name: string) => names.includes(name)),
        () => new Cause.IllegalArgumentError(`${specifier} runs engines ${names.join(', ')}, and the session names ${engine ?? 'none'} of them`),
    );
    yield* Ref.update(state, Struct.evolve({ host: () => Option.some({ specifier, engine: chosen }) }));
    yield* Effect.sync(() => emit(new InitializedEvent()));
    yield* Deferred.await(configured);
    return { specifier, engine: chosen };
});
const finish = Effect.fnUntraced(function* (program: string, result: typeof Evaluated.Type | undefined) {
    const [{ state }, { emit }] = yield* Effect.all([Engine, Client]);
    const held = yield* Ref.get(state);
    const outcome = Option.fromUndefinedOr(result);
    const failed = Option.filterMap(outcome, (each) => ('error' in each ? Result.succeed(each.error) : Result.failVoid));
    const said = Option.match(failed, {
        onNone: () =>
            Option.match(
                Option.filterMap(outcome, (each) => ('value' in each && each.value['@type'] !== 'undefined' ? Result.succeed(each.value) : Result.failVoid)),
                { onNone: () => '', onSome: (value) => `${text(value['#value'])}\n` },
            ),
        onSome: (error) => `${[program, ...Option.toArray(Option.map(Option.fromUndefinedOr(error['@line']), (at) => String(clientLine(held, program, at)))), text(error['#value'])].join(':')}\n`,
    });
    yield* Effect.sync(() => {
        emit(new OutputEvent(said, Option.isSome(failed) ? 'stderr' : 'stdout'));
        emit(new ExitedEvent(Option.isSome(failed) ? 1 : 0));
        emit(new TerminatedEvent());
    });
});
const stopped = Effect.fnUntraced(function* (body: unknown) {
    const [{ state }, { emit }, decoded] = yield* Effect.all([Engine, Client, Schema.decodeUnknownEffect(Stopped)(body)]);
    const error = Option.map(Option.fromUndefinedOr(decoded.error), (thrown) => ({ id: text(thrown['@id']), text: text(thrown['#value']) }));
    const held = yield* Ref.updateAndGet(state, Struct.evolve({ frames: () => Array.ensure(decoded.stack.frameinfo ?? []).length, error: () => error }));
    const event: DebugProtocol.StoppedEvent = new StoppedEvent(Option.isSome(error) ? 'exception' : held.stop, THREAD, Option.getOrUndefined(Option.map(error, Struct.get('text'))));
    const top = yield* Effect.transposeOption(
        Option.map(
            Option.liftPredicate(event.body.reason, (reason) => reason === 'breakpoint'),
            () => select(0),
        ),
    );
    const hits = Option.map(top, (located) => {
        const file = text(located['@file']);
        return Array.filter(held.breakpoints[file] ?? [], ({ line }) => Option.contains(hostLine(held, file, line), located['@line']));
    });
    event.body.hitBreakpointIds = Array.map(
        Option.getOrElse(hits, () => []),
        Struct.get('id'),
    );
    yield* Effect.sync(() => emit(event));
});
const printed = Effect.fnUntraced(function* (body: unknown) {
    const [{ emit }, decoded] = yield* Effect.all([Client, Schema.decodeUnknownEffect(Printed)(body)]);
    yield* Effect.sync(() => emit(new OutputEvent(text(decoded['#value']), 'console')));
});
const renamed = Effect.fnUntraced(function* (body: unknown) {
    const [{ emit }, decoded, { engine }] = yield* Effect.all([Client, Schema.decodeUnknownEffect(Renamed)(body), attached]);
    yield* Effect.when(
        Effect.sync(() => emit(new TerminatedEvent())),
        Effect.succeed(text(decoded['@old']) === engine && text(decoded['@new']) === ''),
    );
});
const relay = Effect.gen(function* () {
    const { messages, scope } = yield* Engine;
    yield* Stream.fromQueue(messages).pipe(Stream.runForEach(HostMessage.$match({ Break: ({ body }) => stopped(body), Print: ({ body }) => printed(body), Renamed: ({ body }) => renamed(body), Ended: ({ program, result }) => finish(program, result) })), Effect.tapCause(Effect.logError), Effect.forkIn(scope));
});
const handlers: Record.ReadonlyRecord<string, (args: unknown) => Effect.Effect<unknown, Error, Engine | Client | FileSystem.FileSystem | Path.Path>> = {
    initialize: Effect.fn('initialize')(function* (args: unknown) {
        const [{ state }, { linesStartAt1 }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.initialize)(args)]);
        yield* Ref.update(state, Struct.evolve({ start: () => (linesStartAt1 === false ? 0 : 1) }));
        return {
            supportsConfigurationDoneRequest: true,
            supportsConditionalBreakpoints: true,
            supportsHitConditionalBreakpoints: true,
            supportsLogPoints: true,
            supportsSetVariable: true,
            supportsExceptionInfoRequest: true,
            supportTerminateDebuggee: true,
            exceptionBreakpointFilters: [{ filter: CAUGHT, label: 'Caught exceptions', default: false }],
        } satisfies DebugProtocol.Capabilities;
    }),
    attach: Effect.fn('attach')(function* (args: unknown) {
        const { specifier, engine } = yield* Schema.decodeUnknownEffect(Arguments.attach)(args);
        yield* connect(specifier, engine);
    }),
    launch: Effect.fn('launch')(function* (args: unknown) {
        const [{ protocol, state, scope, messages }, fs, path] = yield* Effect.all([Engine, FileSystem.FileSystem, Path.Path]);
        const { program, specifier, engine, stopOnEntry = false } = yield* Schema.decodeUnknownEffect(Arguments.launch)(args);
        const source = yield* fs.readFileString(program);
        const { code, map } = path.extname(program) === '.jsx' ? { code: source, map: undefined } : yield* lower(source, lower.extendscript, path.extname(program) === '.ts' ? 'typescript' : 'ecmascript');
        const mapped = yield* lines(code, map);
        yield* Ref.update(state, Struct.evolve({ maps: (maps) => Record.set(maps, program, mapped), stop: (): Stop => (stopOnEntry ? 'entry' : 'breakpoint') }));
        const host = yield* connect(specifier, engine);
        const held = yield* Ref.get(state);
        yield* call(`run of ${program} in ${host.specifier}`, () => protocol.Eval(host.specifier, host.engine, { file: program, source: code, debug: stopOnEntry ? 2 : 1, breakpoints: placement(held, host.engine) })).pipe(
            Effect.flatMap(Schema.decodeUnknownEffect(Schema.UndefinedOr(Evaluated))),
            Effect.flatMap((result) => Queue.offer(messages, HostMessage.Ended({ program, result }))),
            Effect.tapCause(Effect.logError),
            Effect.forkIn(scope),
        );
    }),
    setBreakpoints: Effect.fn('setBreakpoints')(function* (args: unknown) {
        const [{ protocol, state }, { source, breakpoints }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.setBreakpoints)(args)]);
        const held = yield* Ref.updateAndGet(state, (all) => ({
            ...all,
            breakpoints: Record.set(
                all.breakpoints,
                source.path,
                Array.map(breakpoints, (each, index) => ({ ...each, id: all.issued + index })),
            ),
            issued: all.issued + breakpoints.length,
        }));
        const { specifier, engine } = yield* attached;
        yield* submit;
        const read = yield* call(`breakpoints of ${specifier}`, () => protocol.GetBreakpoints(specifier, engine)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Held)));
        const placed = new Set(Array.map(Array.ensure(read.breakpoints.breakpoint ?? []), (each) => `${text(each['@file'])}:${each['@line']}`));
        const reported = ({ id, line }: State['breakpoints'][string][number]): DebugProtocol.Breakpoint =>
            Option.match(hostLine(held, source.path, line), {
                onNone: () => ({ id, verified: false, line }),
                onSome: (host) => ({ id, verified: placed.has(`${source.path}:${host}`), line: clientLine(held, source.path, host) }),
            });
        return { breakpoints: Array.map(held.breakpoints[source.path] ?? [], reported) };
    }),
    setExceptionBreakpoints: Effect.fn('setExceptionBreakpoints')(function* (args: unknown) {
        const [{ state }, { filters }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.setExceptionBreakpoints)(args)]);
        const { host } = yield* Ref.updateAndGet(state, Struct.evolve({ caught: () => filters.includes(CAUGHT) }));
        yield* Effect.when(submit, Effect.succeed(Option.isSome(host)));
    }),
    configurationDone: Effect.fn('configurationDone')(function* () {
        const { configured } = yield* Engine;
        yield* Deferred.succeed(configured, undefined);
    }),
    threads: Effect.fn('threads')(function* () {
        const { engine } = yield* attached;
        return { threads: [new Thread(THREAD, engine)] };
    }),
    stackTrace: Effect.fn('stackTrace')(function* (args: unknown) {
        const [{ protocol, state, sources }, fs, path, { startFrame = 0, levels = 0 }, { specifier, engine }] = yield* Effect.all([Engine, FileSystem.FileSystem, Path.Path, Schema.decodeUnknownEffect(Arguments.stackTrace)(args), attached]);
        const held = yield* Ref.get(state);
        const count = Math.max(0, (levels === 0 ? held.frames : Math.min(held.frames, startFrame + levels)) - startFrame);
        const frame = Effect.fnUntraced(function* (index: number) {
            const located = yield* call(`frame ${index} of ${specifier}`, () => protocol.GetOrSetFrame(specifier, engine, true, index)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Located)));
            const [file, named] = [text(located['@file']), text(located['@name']) || '[anonymous]'];
            const onDisk = yield* fs.exists(file);
            return located['@type'] === 'script' ? new StackFrame(index, named, onDisk ? new Source(path.basename(file), file) : new Source(file || `frame-${index}.jsx`, undefined, sources.create(text(located.source))), clientLine(held, file, located['@line'] ?? 1)) : new StackFrame(index, named);
        });
        return { stackFrames: yield* Effect.forEach(Array.take(Array.range(startFrame, startFrame + count), count), frame), totalFrames: held.frames };
    }),
    scopes: Effect.fn('scopes')(function* (args: unknown) {
        const [{ state, variables }, { frameId }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.scopes)(args)]);
        const [located, local] = [yield* select(frameId), variables.create({ frame: frameId, object: SCOPES.Local })];
        const script = located['@name'] === undefined;
        yield* Effect.when(Ref.update(state, Struct.evolve({ bound: (all) => Record.set(all, String(local), bound(text(located.source))) })), Effect.succeed(script));
        return { scopes: [new DebugScope(script ? 'Script' : 'Local', local), new DebugScope('Global', variables.create({ frame: frameId, object: SCOPES.Global }), true)] };
    }),
    variables: Effect.fn('variables')(function* (args: unknown) {
        const [{ protocol, state }, { variablesReference }, { specifier, engine }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.variables)(args), attached]);
        const [{ frame, object }, names] = [yield* referenced(variablesReference), Record.get((yield* Ref.get(state)).bound, String(variablesReference))];
        const { property } = yield* call(`properties of ${object || 'the frame'} in ${specifier}`, () => protocol.GetProperties(specifier, engine, { object, all: true, max: PAGE })).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Properties)));
        const variable = Effect.fnUntraced(function* (each: typeof Property.Type) {
            const expression = member(object, each['@name']);
            const shown = yield* described(frame, expression, each['#value'] ?? '', each['@type']);
            return { name: each['@name'], evaluateName: expression, ...shown, ...(each['@readonly'] === 'true' ? { presentationHint: { attributes: ['readOnly'] } } : {}) };
        });
        const listed = Array.filter(Array.ensure(property ?? []), (each) => Option.match(names, { onNone: Function.constTrue, onSome: (held) => held.has(each['@name']) }));
        return { variables: yield* Effect.forEach(listed, variable) };
    }),
    setVariable: Effect.fn('setVariable')(function* (args: unknown) {
        const { variablesReference, name, value } = yield* Schema.decodeUnknownEffect(Arguments.setVariable)(args);
        const { frame, object } = yield* referenced(variablesReference);
        const expression = member(object, name);
        const result = yield* evaluated(`${expression} = ${value}`);
        return yield* described(frame, expression, result.value, result.type);
    }),
    evaluate: Effect.fn('evaluate')(function* (args: unknown) {
        const { expression, frameId } = yield* Schema.decodeUnknownEffect(Arguments.evaluate)(args);
        yield* Effect.transposeOption(Option.map(Option.fromUndefinedOr(frameId), select));
        const result = yield* evaluated(expression);
        return { result: result.value, ...(yield* described(frameId, expression, result.value, result.type)) };
    }),
    source: Effect.fn('source')(function* (args: unknown) {
        const [{ sources }, { sourceReference }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.source)(args)]);
        return { content: sources.get(sourceReference, '') };
    }),
    exceptionInfo: Effect.fn('exceptionInfo')(function* () {
        const { state } = yield* Engine;
        const { error } = yield* Ref.get(state);
        const held = yield* Effect.fromOption(error, () => new Cause.NoSuchElementError('exception at this stop'));
        return { exceptionId: held.id, description: held.text, breakMode: 'always' };
    }),
    ...Record.map(
        RESUMES,
        ([command, stop]) =>
            () =>
                resume(command, stop),
    ),
    disconnect: Effect.fn('disconnect')(function* (args: unknown) {
        const [{ protocol, state, scope }, { terminateDebuggee = false }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.disconnect)(args)]);
        const { host, frames } = yield* Ref.get(state);
        const release = ({ specifier, engine }: { readonly specifier: string; readonly engine: string }) =>
            terminateDebuggee
                ? call(`halt in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, 'halt', { shutdown: true }))
                : Effect.andThen(
                      call(`breakpoints of ${specifier}`, () => protocol.SetBreakpoints(specifier, { '@engine': engine, '@flags': UNCAUGHT_ONLY, breakpoint: [] })),
                      Effect.when(
                          call(`continue in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, 'continue', { shutdown: true })),
                          Effect.succeed(frames > 0),
                      ),
                  );
        yield* Effect.transposeOption(Option.map(host, release));
        yield* Scope.close(scope, Exit.void);
    }),
};
const dispatch = (request: DebugProtocol.Request) =>
    Effect.flatMap(
        Effect.fromOption(Record.get(handlers, request.command), () => new Cause.IllegalArgumentError(`${request.command} is no request this adapter serves`)),
        (handle) => handle(request.arguments),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

class ExtendScriptSession extends DebugSession {
    readonly #runtime = ManagedRuntime.make(
        Engine.layer.pipe(
            Layer.provideMerge(
                Layer.mergeAll(
                    layer,
                    Layer.succeed(Logger.LogToStderr, true),
                    Layer.succeed(Client)({
                        emit: (event) => {
                            this.sendEvent(event);
                        },
                    }),
                ),
            ),
        ),
    );
    constructor() {
        super();
        this.#runtime.runFork(relay);
    }
    protected override dispatchRequest(request: DebugProtocol.Request): void {
        this.#runtime.runFork(
            dispatch(request).pipe(
                Effect.match({
                    onFailure: (error) => {
                        this.sendResponse(new Response(request, error.message));
                    },
                    onSuccess: (body) => {
                        this.sendResponse(Object.assign(new Response(request), { body }));
                    },
                }),
            ),
        );
    }
}

DebugSession.run(ExtendScriptSession);
