import { createRequire } from 'node:module';
import { layer } from '@effect/platform-node/NodeServices';
import { HostError } from '@rasm/object-model/host-error';
import { DebugSession, Scope as DebugScope, ExitedEvent, Handles, InitializedEvent, OutputEvent, Response, Source, StackFrame, StoppedEvent, TerminatedEvent, Thread } from '@vscode/debugadapter';
import type { DebugProtocol } from '@vscode/debugprotocol';
import { parse } from 'acorn-loose';
import { base, simple } from 'acorn-walk';
import { Array, Cause, Config, Context, Data, Deferred, Effect, Exit, FileSystem, Function, Layer, Logger, ManagedRuntime, Option, Order, Path, pipe, Predicate, Queue, Record, Ref, Result, Schema, SchemaGetter, Semaphore, Stream, String as Strings, Struct } from 'effect';
import { ExtendScript } from '#/script.node';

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
    readonly maps: Record.ReadonlyRecord<string, Lines>;
    readonly caught: boolean;
    readonly frames: number;
    readonly bound: Record.ReadonlyRecord<string, ReadonlySet<string>>;
    readonly stop: Stop;
    readonly error: Option.Option<{ readonly id: string; readonly text: string }>;
}
type Listener = Record<'OnESTKBreak' | 'OnESTKPrint' | 'OnESTKExit' | 'OnESTKEngineName' | 'OnESTKLaunchConnectRequest' | 'OnESTKBreakConnectRequest', (body: unknown) => void>;
type Command = 'continue' | 'break' | 'halt' | 'stepover' | 'stepinto' | 'stepout';
type Stop = 'entry' | 'breakpoint' | 'step' | 'pause';
type HostMessage = Data.TaggedEnum<{ Break: { readonly body: unknown }; Print: { readonly body: unknown }; Renamed: { readonly body: unknown }; Ended: { readonly program: string; readonly result: typeof Evaluated.Type | undefined } }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const THREAD = 1;
const CAUGHT = 'caught';
const PLAIN = new Set(['undefined', 'null', 'boolean', 'number', 'string', 'Function']);
const RESUMES = { continue: ['continue', 'breakpoint'], next: ['stepover', 'step'], stepIn: ['stepinto', 'step'], stepOut: ['stepout', 'step'], pause: ['break', 'pause'] } as const satisfies Record.ReadonlyRecord<string, readonly [Command, Stop]>;

// --- [MODELS] --------------------------------------------------------------------------

const HostMessage = Data.taggedEnum<HostMessage>();
const fn = <F extends (...args: never[]) => unknown>() => Schema.declare<F>((value): value is F => Predicate.isFunction(value));
const xmlList = <K extends string, S extends Schema.Top>(key: K, item: S) =>
    Schema.Union([
        Schema.Record(Schema.Literal(key), Schema.ArrayEnsure(item)).pipe(Schema.decodeTo(item.pipe(Schema.toType, Schema.Array), { decode: SchemaGetter.transform((record) => record[key]), encode: SchemaGetter.forbiddenEncoding })),
        Schema.Union([Schema.Literal(''), Schema.Struct({})]).pipe(Schema.decodeTo(item.pipe(Schema.toType, Schema.Array), { decode: SchemaGetter.transform(Array.empty), encode: SchemaGetter.forbiddenEncoding })),
    ]);
const XmlText = Schema.Union([Schema.String, Schema.Finite, Schema.Boolean]).pipe(Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform(String), encode: SchemaGetter.forbiddenEncoding }));
const XmlTextDefault = XmlText.pipe(Schema.withDecodingDefaultKey(Effect.succeed('')));
const CoreModule = Schema.Struct({
    RegisterConnectionHandler: fn<(handler: Handler) => void>(),
    UnregisterConnectionHandler: fn<(handler: Handler) => void>(),
    ResolveApplicationSpecifier: fn<(partial: string) => string>(),
    IsApplicationRunning: fn<(specifier: string) => boolean>(),
});
const ProtocolModule = Schema.Struct({
    Connect: fn<(specifier: string, timeout: number) => Promise<unknown>>(),
    SetBreakpoints: fn<(specifier: string, placement: Placement) => Promise<void>>(),
    GetBreakpoints: fn<(specifier: string, engine: string) => Promise<unknown>>(),
    GetOrSetFrame: fn<(specifier: string, engine: string, get: boolean, frame: number) => Promise<unknown>>(),
    GetProperties: fn<(specifier: string, engine: string, options: { readonly object: string; readonly all: boolean; readonly max: number }) => Promise<unknown>>(),
    SendDebugCommand: fn<(specifier: string, engine: string, command: Command, options: { readonly breakpoints?: Placement; readonly shutdown?: boolean }) => Promise<void>>(),
    Eval: fn<(specifier: string, engine: string, options: { readonly source: string; readonly debug: number; readonly file?: string; readonly breakpoints?: Placement }) => Promise<unknown>>(),
    DeliverDirectMessage: fn<(listener: Listener, xml: string) => void>(),
});
const Sent = Schema.Struct({ sender: Schema.String, body: Schema.String });
const Engines = Schema.Struct({ engines: xmlList('engine', Schema.Struct({ '@name': XmlText })) });
const Held = Schema.Struct({ breakpoints: xmlList('breakpoint', Schema.Struct({ '@file': XmlText, '@line': Schema.Finite })) });
const Stopped = Schema.Struct({ '@engine': XmlTextDefault, stack: xmlList('frameinfo', XmlText), error: Schema.OptionFromOptionalKey(Schema.Struct({ '#value': XmlTextDefault, '@id': XmlTextDefault })) });
const Printed = Schema.Struct({ '@engine': XmlTextDefault, '#value': XmlTextDefault });
const Renamed = Schema.Struct({ '@old': XmlTextDefault, '@new': XmlTextDefault });
const Located = Schema.Struct({ '@type': Schema.String, '@file': XmlTextDefault, '@line': Schema.Finite.pipe(Schema.withDecodingDefaultKey(Effect.succeed(1))), '@name': Schema.OptionFromOptionalKey(XmlText), source: XmlTextDefault });
const Property = Schema.Struct({
    '@name': Schema.String,
    '@type': Schema.String,
    '#value': Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed(''))),
    '@readonly': Schema.String.pipe(Schema.decodeTo(Schema.Boolean, { decode: SchemaGetter.transform((value) => value === 'true'), encode: SchemaGetter.forbiddenEncoding }), Schema.withDecodingDefaultTypeKey(Effect.succeed(false))),
});
const Properties = xmlList('property', Property);
const Evaluated = Schema.Union([
    Schema.Struct({ _tag: Schema.tagDefaultOmit('Value'), value: Schema.Struct({ '#value': XmlTextDefault, '@type': Schema.String }) }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('Error'), error: Schema.Struct({ '#value': XmlTextDefault, '@line': Schema.OptionFromOptionalKey(Schema.Int) }) }),
]).pipe(Schema.toTaggedUnion('_tag'));
const OptionalEvaluated = Schema.UndefinedOr(Evaluated);
const NonNegativeInt = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));
const Requested = Schema.Struct({ line: Schema.Int, condition: Schema.optionalKey(Schema.String), hitCondition: Schema.optionalKey(Schema.FiniteFromString.check(Schema.isInt())), logMessage: Schema.optionalKey(Schema.String) });
const Arguments = {
    initialize: Schema.Struct({ linesStartAt1: Schema.optionalKey(Schema.Boolean) }),
    attach: Schema.Struct({ specifier: Schema.String, engine: Schema.optionalKey(Schema.String) }),
    launch: Schema.Struct({ program: Schema.String, specifier: Schema.String, engine: Schema.optionalKey(Schema.String), stopOnEntry: Schema.optionalKey(Schema.Boolean) }),
    setBreakpoints: Schema.Struct({ source: Schema.Struct({ path: Schema.String }), breakpoints: Schema.Array(Requested).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
    setExceptionBreakpoints: Schema.Struct({ filters: Schema.Array(Schema.String) }),
    stackTrace: Schema.Struct({ startFrame: Schema.optionalKey(NonNegativeInt), levels: Schema.optionalKey(NonNegativeInt) }),
    scopes: Schema.Struct({ frameId: Schema.Int }),
    variables: Schema.Struct({ variablesReference: Schema.Int }),
    setVariable: Schema.Struct({ variablesReference: Schema.Int, name: Schema.String, value: Schema.String }),
    evaluate: Schema.Struct({ expression: Schema.String, frameId: Schema.optionalKey(Schema.Int) }),
    source: Schema.Struct({ sourceReference: Schema.Int }),
    disconnect: Schema.Struct({ terminateDebuggee: Schema.optionalKey(Schema.Boolean) }),
};

// --- [SERVICES] ------------------------------------------------------------------------

const loadModule = <S extends Schema.Top>(required: NodeJS.Require, path: Path.Path, folder: string, file: string, schema: S) => {
    const refused = HostError.refused(`Adobe ExtendScript debugger core ${file} under ${folder}`);
    return Effect.try({ try: (): unknown => required(path.join(folder, 'extension', 'dist', 'core', file)), catch: refused }).pipe(Effect.flatMap((loaded) => Schema.decodeUnknownEffect(schema)(loaded).pipe(Effect.mapError(refused))));
};

class Client extends Context.Service<Client, { readonly emit: (event: DebugProtocol.Event) => void }>()('@rasm/extendscript/debug-adapter.node/Client') {}

class Engine extends Context.Service<Engine>()('@rasm/extendscript/debug-adapter.node/Engine', {
    make: Effect.gen(function* () {
        const [path, folder, scope] = yield* Effect.all([Path.Path, Config.String('EXTENDSCRIPT_DEBUG'), Effect.scope]);
        const required = createRequire(import.meta.url);
        const [core, protocol, messages, state, issued, configured, frameLock] = yield* Effect.all([
            loadModule(required, path, folder, 'ESDCore.js', CoreModule),
            loadModule(required, path, folder, 'ESTK3DebuggingProtocol.js', ProtocolModule),
            Queue.unbounded<HostMessage>(),
            Ref.make<State>({ host: Option.none(), start: 1, breakpoints: Record.empty(), maps: Record.empty(), caught: false, frames: 0, bound: Record.empty(), stop: 'breakpoint', error: Option.none() }),
            Ref.make(0),
            Deferred.make<void>(),
            Semaphore.make(1),
        ]);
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
                if (Schema.is(Sent)(message) && Option.exists(Ref.getUnsafe(state).host, ({ specifier }) => message.sender.split('#')[0] === specifier)) {
                    protocol.DeliverDirectMessage(listener, message.body);
                }
                return true;
            },
        };
        const register = Effect.try({ try: () => core.RegisterConnectionHandler(handler), catch: HostError.refused(`Adobe ExtendScript debugger core under ${folder}`) });
        const unregister = Effect.try({ try: () => core.UnregisterConnectionHandler(handler), catch: HostError.refused(`Adobe ExtendScript debugger core under ${folder}`) }).pipe(Effect.ignore({ log: true }));
        yield* Effect.acquireRelease(register, () => unregister);
        return { core, protocol, messages, state, issued, scope, configured, frameLock, variables: new Handles<{ readonly frame: Option.Option<number>; readonly object: Option.Option<string> }>(), sources: new Handles<string>() };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const collectBindings = (source: string): ReadonlySet<string> => {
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
const member = (object: Option.Option<string>, name: string) => Option.match(object, { onNone: () => name, onSome: (prefix) => `${prefix}[${JSON.stringify(name)}]` });
const invoke = <A>(subject: string, run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: HostError.refused(subject) });
const withFrameLock = <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.flatMap(Engine, ({ frameLock }) => frameLock.withPermits(1)(effect));
const formatLog = (message: string) =>
    `$.writeln(${message
        .split(/\{(?<expression>[^{}]*)\}/u)
        .map((part, index) => (index % 2 === 0 ? JSON.stringify(part) : `(${part})`))
        .join(' + ')})`;
const formatCondition = ({ condition, logMessage }: typeof Requested.Type) => {
    const test = Option.filter(Option.fromUndefinedOr(condition), Strings.isNonEmpty);
    const parts = Array.getSomes([Option.map(test, (held) => (logMessage === undefined ? held : `(${held})`)), Option.map(Option.fromUndefinedOr(logMessage), (message) => `(${formatLog(message)}, false)`)]);
    return Array.isReadonlyArrayNonEmpty(parts) ? Option.some(parts.join(' && ')) : Option.none();
};
const hostLine = ({ maps, start }: State, file: string, line: number) => Option.match(Record.get(maps, file), { onNone: () => Option.some(line - start + 1), onSome: (mapped) => mapped.host(line - start + 1) });
const clientLine = ({ maps, start }: State, file: string, host: number) => Option.match(Record.get(maps, file), { onNone: () => host, onSome: (mapped) => mapped.source(host) }) - 1 + start;
const toBreakpoint = (held: State, file: string) => (each: typeof Requested.Type) =>
    Option.match(hostLine(held, file, each.line), {
        onNone: () => Result.failVoid,
        onSome: (line): Result.Result<Placed, void> =>
            Result.succeed({
                '@file': file,
                '@line': line,
                '@enabled': true,
                ...Option.getOrUndefined(Option.map(formatCondition(each), (value) => ({ '#value': value }))),
                ...(each.hitCondition === undefined ? {} : { '@hits': each.hitCondition, '@count': 0 }),
            }),
    });
const buildPlacement = (held: State, engine: string): Placement => ({ '@engine': engine, '@flags': held.caught ? 0 : 1024, breakpoint: Record.collect(held.breakpoints, (file, requested) => Array.filterMap(requested, toBreakpoint(held, file))).flat() });
const buildLines = (code: string, origin: (line: number) => Option.Option<number>): Lines => {
    const pairs = pipe(
        Array.range(1, code.split('\n').length),
        Array.filterMap((host) => Option.match(origin(host), { onNone: () => Result.failVoid, onSome: (line) => Result.succeed({ host, line }) })),
        Array.sort(Order.Struct({ line: Order.Number, host: Order.Number })),
    );
    return { host: (line) => Array.findFirst(pairs, (pair) => pair.line >= line).pipe(Option.map(Struct.get('host'))), source: (host) => Option.getOrElse(origin(host), () => host) };
};
const requireHost = Effect.gen(function* () {
    const { state } = yield* Engine;
    const { host } = yield* Ref.get(state);
    return yield* Effect.fromOption(host, () => HostError.of({ _tag: 'Unavailable' }, 'ExtendScript engine for session')());
});
const submit = Effect.gen(function* () {
    const [{ protocol, state }, { specifier, engine }] = yield* Effect.all([Engine, requireHost]);
    const held = yield* Ref.get(state);
    return yield* invoke(`breakpoints of ${specifier}`, () => protocol.SetBreakpoints(specifier, buildPlacement(held, engine)));
});
const resume = Effect.fnUntraced(function* (command: Command, stop: Stop) {
    const [{ protocol, state, variables, sources }, { specifier, engine }] = yield* Effect.all([Engine, requireHost]);
    const held = yield* Ref.updateAndGet(state, Struct.evolve({ stop: (): Stop => stop, frames: () => 0, bound: () => Record.empty(), error: () => Option.none() }));
    yield* Effect.sync(() => {
        variables.reset();
        sources.reset();
    });
    return yield* invoke(`${command} in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, command, { breakpoints: buildPlacement(held, engine) }));
});
const select = Effect.fnUntraced(function* (frame: number) {
    const [{ protocol }, { specifier, engine }] = yield* Effect.all([Engine, requireHost]);
    return yield* invoke(`frame ${frame} of ${specifier}`, () => protocol.GetOrSetFrame(specifier, engine, false, frame)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Located)));
});
const evaluateExpression = Effect.fnUntraced(function* (expression: string) {
    const [{ protocol }, { specifier, engine }] = yield* Effect.all([Engine, requireHost]);
    const decoded = yield* invoke(`evaluation in ${specifier}`, () => protocol.Eval(specifier, engine, { source: expression, debug: 0 })).pipe(Effect.flatMap(Schema.decodeUnknownEffect(OptionalEvaluated)));
    if (decoded === undefined) {
        return yield* HostError.refused(`evaluation of ${expression} in ${specifier}`)();
    }
    return yield* Evaluated.match(decoded, {
        Value: ({ value }) => Effect.succeed({ value: value['#value'], type: value['@type'] }),
        Error: ({ error }) => HostError.thrown(`${expression}: ${error['#value']}`, error['@line'])(),
    });
});
const describeVariable = Effect.fnUntraced(function* (frame: Option.Option<number>, object: Option.Option<string>, value: string, type: string) {
    const { variables } = yield* Engine;
    return { value, type, variablesReference: PLAIN.has(type) ? 0 : variables.create({ frame, object }) };
});
const resolveVariable = Effect.fnUntraced(function* (variablesReference: number) {
    const { variables } = yield* Engine;
    const held = yield* Effect.fromOption(Option.fromUndefinedOr(variables.get(variablesReference)), HostError.of({ _tag: 'Unavailable' }, `variables reference ${variablesReference} at stop`));
    yield* Effect.transposeOption(Option.map(held.frame, select));
    return held;
});
const connect = Effect.fnUntraced(function* (requested: string, engine: string | undefined) {
    const [{ core, protocol, state, configured }, { emit }] = yield* Effect.all([Engine, Client]);
    const specifier = yield* Effect.try({ try: () => core.ResolveApplicationSpecifier(requested), catch: HostError.refused(`application specifier ${requested}`) });
    yield* Effect.filterOrFail(Effect.try({ try: () => core.IsApplicationRunning(specifier), catch: HostError.refused(`running status of ${specifier}`) }), Predicate.isTruthy, () => HostError.of({ _tag: 'Unavailable' }, `running instance of ${specifier}`)());
    const { engines } = yield* invoke(`connection to ${specifier}`, () => protocol.Connect(specifier, 60)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Engines)));
    const names = Array.map(engines, Struct.get('@name'));
    const chosen = yield* Effect.fromOption(engine === undefined ? Option.filter(Array.head(names), () => names.length === 1) : Option.liftPredicate(engine, (name: string) => names.includes(name)), () => new Cause.IllegalArgumentError(`engine ${engine ?? 'unset'}: ${specifier} runs ${names.join(', ')}`));
    yield* Ref.update(state, Struct.evolve({ host: () => Option.some({ specifier, engine: chosen }) }));
    yield* Effect.sync(() => emit(new InitializedEvent()));
    yield* Deferred.await(configured);
    return { specifier, engine: chosen };
});
const finish = Effect.fnUntraced(function* (program: string, result: typeof Evaluated.Type | undefined) {
    const [{ state }, { emit }] = yield* Effect.all([Engine, Client]);
    const held = yield* Ref.get(state);
    const isError = result?._tag === 'Error';
    const said =
        result === undefined
            ? ''
            : Evaluated.match(result, {
                  Value: ({ value }) => (value['@type'] === 'undefined' ? '' : `${value['#value']}\n`),
                  Error: ({ error }) => `${[program, ...Option.toArray(Option.map(error['@line'], (at) => String(clientLine(held, program, at)))), error['#value']].join(':')}\n`,
              });
    yield* Effect.sync(() => {
        if (said.length > 0) {
            emit(new OutputEvent(said, isError ? 'stderr' : 'stdout'));
        }
        emit(new ExitedEvent(isError ? 1 : 0));
        emit(new TerminatedEvent());
    });
});
const handleBreak = Effect.fnUntraced(function* (body: unknown) {
    const [{ state }, { emit }, decoded, { engine }] = yield* Effect.all([Engine, Client, Schema.decodeUnknownEffect(Stopped)(body), requireHost]);
    if (decoded['@engine'] !== '' && decoded['@engine'] !== engine) {
        return;
    }
    const error = Option.map(decoded.error, (thrown) => ({ id: thrown['@id'], text: thrown['#value'] }));
    const held = yield* Ref.updateAndGet(state, Struct.evolve({ frames: () => decoded.stack.length, error: () => error }));
    const event: DebugProtocol.StoppedEvent = new StoppedEvent(Option.isSome(error) ? 'exception' : held.stop, THREAD, Option.getOrUndefined(Option.map(error, Struct.get('text'))));
    const top = yield* Effect.when(withFrameLock(select(0)), Effect.succeed(event.body.reason === 'breakpoint'));
    const located = Option.getOrUndefined(top);
    const hits = located === undefined ? [] : Array.filter(held.breakpoints[located['@file']] ?? [], ({ line }) => Option.contains(hostLine(held, located['@file'], line), located['@line']));
    if (hits.length > 0) {
        event.body.hitBreakpointIds = Array.map(hits, Struct.get('id'));
    }
    yield* Effect.sync(() => emit(event));
});
const handlePrint = Effect.fnUntraced(function* (body: unknown) {
    const [{ emit }, decoded, { engine }] = yield* Effect.all([Client, Schema.decodeUnknownEffect(Printed)(body), requireHost]);
    if (decoded['@engine'] !== '' && decoded['@engine'] !== engine) {
        return;
    }
    yield* Effect.sync(() => emit(new OutputEvent(decoded['#value'], 'console')));
});
const handleEngineRename = Effect.fnUntraced(function* (body: unknown) {
    const [{ state }, { emit }, decoded, { specifier, engine }] = yield* Effect.all([Engine, Client, Schema.decodeUnknownEffect(Renamed)(body), requireHost]);
    if (decoded['@old'] !== engine) {
        return;
    }
    if (decoded['@new'] === '') {
        yield* Effect.sync(() => emit(new TerminatedEvent()));
        return;
    }
    yield* Ref.update(state, Struct.evolve({ host: () => Option.some({ specifier, engine: decoded['@new'] }) }));
});
const relayMessage = (message: HostMessage) =>
    HostMessage.$match(message, {
        Break: ({ body }) => handleBreak(body),
        Print: ({ body }) => handlePrint(body),
        Renamed: ({ body }) => handleEngineRename(body),
        Ended: ({ program, result }) => finish(program, result),
    }).pipe(Effect.catchCause(Effect.logError));
const readFrame = Effect.fnUntraced(function* (held: State, specifier: string, engine: string, index: number) {
    const [{ protocol, sources }, fs, path] = yield* Effect.all([Engine, FileSystem.FileSystem, Path.Path]);
    const located = yield* invoke(`frame ${index} of ${specifier}`, () => protocol.GetOrSetFrame(specifier, engine, true, index)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Located)));
    const file = located['@file'];
    const named = Option.getOrElse(located['@name'], () => '[anonymous]');
    const onDisk = located['@type'] === 'script' && path.isAbsolute(file) ? yield* fs.exists(file) : false;
    return located['@type'] === 'script' ? new StackFrame(index, named, onDisk ? new Source(path.basename(file), file) : new Source(file || `frame-${index}.jsx`, undefined, sources.create(located.source)), clientLine(held, file, located['@line'])) : new StackFrame(index, named);
});
const formatVariable = (frame: Option.Option<number>, object: Option.Option<string>) =>
    Effect.fnUntraced(function* (each: typeof Property.Type) {
        const expression = member(object, each['@name']);
        const shown = yield* describeVariable(frame, Option.some(expression), each['#value'], each['@type']);
        return { name: each['@name'], evaluateName: expression, ...shown, ...(each['@readonly'] ? { presentationHint: { attributes: ['readOnly'] } } : {}) };
    });
const releaseHost = Effect.fnUntraced(function* (held: State, terminateDebuggee: boolean, { specifier, engine }: { readonly specifier: string; readonly engine: string }) {
    const { protocol } = yield* Engine;
    if (terminateDebuggee) {
        yield* invoke(`halt in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, 'halt', { shutdown: true }));
        return;
    }
    yield* invoke(`breakpoints of ${specifier}`, () => protocol.SetBreakpoints(specifier, buildPlacement({ ...held, breakpoints: Record.empty(), caught: false }, engine)));
    yield* Effect.when(
        invoke(`continue in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, 'continue', { shutdown: true })),
        Effect.succeed(held.frames > 0),
    );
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
        const total = source.length === 0 ? 0 : source.split('\n').length;
        const lowered = path.extname(program) === '.jsx' ? undefined : yield* ExtendScript.lower(source, program);
        const code = lowered === undefined ? source : lowered.code;
        const mapped: Lines = lowered === undefined ? { host: (line) => (line >= 1 && line <= total ? Option.some(line) : Option.none()), source: Function.identity } : buildLines(lowered.code, lowered.origin);
        yield* Ref.update(state, Struct.evolve({ maps: (maps) => Record.set(maps, program, mapped), stop: (): Stop => (stopOnEntry ? 'entry' : 'breakpoint') }));
        const host = yield* connect(specifier, engine);
        const held = yield* Ref.get(state);
        yield* invoke(`run of ${program} in ${host.specifier}`, () => protocol.Eval(host.specifier, host.engine, { file: program, source: code, debug: stopOnEntry ? 2 : 1, breakpoints: buildPlacement(held, host.engine) })).pipe(
            Effect.flatMap(Schema.decodeUnknownEffect(OptionalEvaluated)),
            Effect.catch((error) => Effect.succeed(Evaluated.cases.Error.make({ error: { '#value': error.message, '@line': Option.none() } }))),
            Effect.flatMap((result) => Queue.offer(messages, HostMessage.Ended({ program, result }))),
            Effect.tapCause(Effect.logError),
            Effect.forkIn(scope),
        );
    }),
    setBreakpoints: Effect.fn('setBreakpoints')(function* (args: unknown) {
        const [{ protocol, state, issued }, { source, breakpoints }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.setBreakpoints)(args)]);
        const first = yield* Ref.getAndUpdate(issued, (count) => count + breakpoints.length);
        const entries = Array.map(breakpoints, (each, index) => ({ ...each, id: first + index }));
        const held = yield* Ref.updateAndGet(state, Struct.evolve({ breakpoints: (all) => Record.set(all, source.path, entries) }));
        const { specifier, engine } = yield* requireHost;
        yield* submit;
        const { breakpoints: active } = yield* invoke(`breakpoints of ${specifier}`, () => protocol.GetBreakpoints(specifier, engine)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Held)));
        const placed = new Set(Array.map(active, (each) => `${each['@file']}:${each['@line']}`));
        return {
            breakpoints: Array.map(entries, ({ id, line }): DebugProtocol.Breakpoint =>
                Option.match(hostLine(held, source.path, line), {
                    onNone: () => ({ id, verified: false, line }),
                    onSome: (host) => ({ id, verified: placed.has(`${source.path}:${host}`), line: clientLine(held, source.path, host) }),
                }),
            ),
        };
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
        const { engine } = yield* requireHost;
        return { threads: [new Thread(THREAD, engine)] };
    }),
    stackTrace: Effect.fn('stackTrace')(function* (args: unknown) {
        const [{ state }, { startFrame = 0, levels = 0 }, { specifier, engine }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.stackTrace)(args), requireHost]);
        const held = yield* Ref.get(state);
        const count = Math.max(0, (levels === 0 ? held.frames : Math.min(held.frames, startFrame + levels)) - startFrame);
        return {
            stackFrames: yield* Effect.forEach(
                Array.makeBy(count, (offset) => startFrame + offset),
                (index) => readFrame(held, specifier, engine, index),
            ),
            totalFrames: held.frames,
        };
    }),
    scopes: Effect.fn('scopes')(function* (args: unknown) {
        const [{ state, variables }, { frameId }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.scopes)(args)]);
        const [located, local] = [yield* select(frameId), variables.create({ frame: Option.some(frameId), object: Option.none() })];
        const script = Option.isNone(located['@name']);
        yield* Effect.when(Ref.update(state, Struct.evolve({ bound: (all) => Record.set(all, String(local), collectBindings(located.source)) })), Effect.succeed(script));
        return { scopes: [new DebugScope(script ? 'Script' : 'Local', local), new DebugScope('Global', variables.create({ frame: Option.some(frameId), object: Option.some('$.global') }), true)] };
    }, withFrameLock),
    variables: Effect.fn('variables')(function* (args: unknown) {
        const [{ protocol, state }, { variablesReference }, { specifier, engine }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.variables)(args), requireHost]);
        const [{ frame, object }, names] = [yield* resolveVariable(variablesReference), Record.get((yield* Ref.get(state)).bound, String(variablesReference))];
        const target = Option.getOrElse(object, () => '');
        const properties = yield* invoke(`properties of ${Option.getOrElse(object, () => 'frame')} in ${specifier}`, () => protocol.GetProperties(specifier, engine, { object: target, all: true, max: 100 })).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Properties)));
        const listed = Option.match(names, { onNone: () => properties, onSome: (held) => Array.filter(properties, (each) => held.has(each['@name'])) });
        return { variables: yield* Effect.forEach(listed, formatVariable(frame, object)) };
    }, withFrameLock),
    setVariable: Effect.fn('setVariable')(function* (args: unknown) {
        const { variablesReference, name, value } = yield* Schema.decodeUnknownEffect(Arguments.setVariable)(args);
        const { frame, object } = yield* resolveVariable(variablesReference);
        const expression = member(object, name);
        const result = yield* evaluateExpression(`${expression} = (${value})`);
        return yield* describeVariable(frame, Option.some(expression), result.value, result.type);
    }, withFrameLock),
    evaluate: Effect.fn('evaluate')(function* (args: unknown) {
        const { expression, frameId } = yield* Schema.decodeUnknownEffect(Arguments.evaluate)(args);
        const frame = Option.fromUndefinedOr(frameId);
        yield* Effect.transposeOption(Option.map(frame, select));
        const result = yield* evaluateExpression(expression);
        const { type, variablesReference } = yield* describeVariable(frame, Option.some(`(${expression})`), result.value, result.type);
        return { result: result.value, type, variablesReference };
    }, withFrameLock),
    source: Effect.fn('source')(function* (args: unknown) {
        const [{ sources }, { sourceReference }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.source)(args)]);
        return { content: sources.get(sourceReference, '') };
    }),
    exceptionInfo: Effect.fn('exceptionInfo')(function* () {
        const { state } = yield* Engine;
        const { error } = yield* Ref.get(state);
        const held = yield* Effect.fromOption(error, () => new Cause.NoSuchElementError('exception at stop'));
        return { exceptionId: held.id, description: held.text, breakMode: 'always' };
    }),
    ...Record.map(
        RESUMES,
        ([command, stop]) =>
            () =>
                resume(command, stop),
    ),
    disconnect: Effect.fn('disconnect')(function* (args: unknown) {
        const [{ state }, { terminateDebuggee = false }] = yield* Effect.all([Engine, Schema.decodeUnknownEffect(Arguments.disconnect)(args)]);
        const held = yield* Ref.get(state);
        yield* Option.match(held.host, { onNone: () => Effect.void, onSome: (host) => releaseHost(held, terminateDebuggee, host) });
    }),
};
const dispatch = (request: DebugProtocol.Request) =>
    Effect.flatMap(
        Effect.fromOption(Record.get(handlers, request.command), () => new Cause.IllegalArgumentError(`request ${request.command}: unsupported`)),
        (handle) => handle(request.arguments ?? {}),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

class ExtendScriptDebugSession extends DebugSession {
    static readonly start = () => DebugSession.run(ExtendScriptDebugSession);
    readonly #runtime = Effect.gen(function* () {
        const { messages } = yield* Engine;
        yield* Stream.fromQueue(messages).pipe(Stream.runForEach(relayMessage), Effect.forkScoped);
    }).pipe(
        Layer.effectDiscard,
        Layer.provideMerge(Engine.layer),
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
        ManagedRuntime.make,
    );
    protected override dispatchRequest(request: DebugProtocol.Request): void {
        this.#runtime.runCallback(dispatch(request), {
            onExit: (exit) => {
                if (Exit.isSuccess(exit)) {
                    this.sendResponse(Object.assign(new Response(request), { body: exit.value }));
                } else {
                    const failure = Cause.squash(exit.cause);
                    const message = Error.isError(failure) && failure.message.length > 0 ? failure.message : Cause.pretty(exit.cause);
                    this.sendResponse(new Response(request, message));
                }
                if (request.command === 'disconnect') {
                    Effect.runFork(this.#runtime.disposeEffect);
                }
            },
        });
    }
    override shutdown(): void {
        Effect.runFork(this.#runtime.disposeEffect);
        super.shutdown();
    }
}

if (import.meta.main) {
    ExtendScriptDebugSession.start();
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScriptDebugSession };
