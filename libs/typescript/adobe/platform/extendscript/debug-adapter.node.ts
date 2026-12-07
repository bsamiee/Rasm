import { createRequire } from 'node:module';
import { layer } from '@effect/platform-node/NodeServices';
import { HostError } from '@rasm/object-model/errors';
import { DebugSession, ExitedEvent, Handles, InitializedEvent, OutputEvent, Response, Scope, Source, StackFrame, StoppedEvent, TerminatedEvent, Thread } from '@vscode/debugadapter';
import type { DebugProtocol } from '@vscode/debugprotocol';
import { parse } from 'acorn-loose';
import { base, simple } from 'acorn-walk';
import { Array, Cause, Config, Context, Data, Deferred, Effect, Exit, FileSystem, Function, Layer, Logger, ManagedRuntime, Number, Option, Order, Path, Predicate, Queue, Record, Ref, Result, Schema, SchemaGetter, Semaphore, Stream, Struct } from 'effect';
import { ExtendScript } from '#/script.node';

// --- [TYPES] ---------------------------------------------------------------------------

interface SessionState {
    readonly host: Option.Option<{ readonly specifier: string; readonly engine: string; readonly mode: 'attach' | 'launch' }>;
    readonly firstLine: number;
    readonly breakpoints: Record.ReadonlyRecord<string, readonly (Requested & { readonly id: number })[]>;
    readonly maps: Record.ReadonlyRecord<string, LineMap>;
    readonly caught: boolean;
    readonly frames: number;
    readonly stop: Stop;
    readonly error: Stopped['error'];
}
interface Handler {
    readonly handleDebugProtocolMessage: (reason: number, message: unknown) => boolean;
}
type BreakpointSet = ReturnType<typeof buildBreakpointSet>;
type LineMap = ReturnType<typeof buildLineMap>;
type Listener = Record<'OnESTKBreak' | 'OnESTKPrint' | 'OnESTKExit' | 'OnESTKEngineName' | 'OnESTKLaunchConnectRequest' | 'OnESTKBreakConnectRequest', (body: unknown) => void>;
type Command = 'continue' | 'break' | 'halt' | 'stepover' | 'stepinto' | 'stepout';
type Stop = 'entry' | 'breakpoint' | 'step' | 'pause';

// --- [CONSTANTS] -----------------------------------------------------------------------

const THREAD = 1;
const CAUGHT = 'caught';
const LEAF_TYPES = new Set(['undefined', 'null', 'boolean', 'number', 'string', 'error', 'Function']);
const RESUME_COMMANDS = { continue: ['continue', 'breakpoint'], next: ['stepover', 'step'], stepIn: ['stepinto', 'step'], stepOut: ['stepout', 'step'], pause: ['break', 'pause'] } as const satisfies Record.ReadonlyRecord<string, readonly [Command, Stop]>;

// --- [MODELS] --------------------------------------------------------------------------

const fn = <F extends (...args: never[]) => unknown>() => Schema.declare<F>((value): value is F => Predicate.isFunction(value));
const XmlText = Schema.Union([Schema.String, Schema.Finite, Schema.Boolean]).pipe(Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform(String), encode: SchemaGetter.forbiddenEncoding }));
const XmlTextDefault = XmlText.pipe(Schema.withDecodingDefaultKey(Effect.succeed('')));
const xmlList = <K extends string, S extends Schema.Top>(key: K, element: S) =>
    Schema.Union([Schema.Literal(''), Schema.Record(Schema.Literal(key), Schema.ArrayEnsure(element).pipe(Schema.withDecodingDefaultTypeKey(Effect.sync(Array.empty))))]).pipe(
        Schema.decodeTo(element.pipe(Schema.toType, Schema.Array), {
            decode: SchemaGetter.transform((container) => (container === '' ? Array.empty() : container[key])),
            encode: SchemaGetter.forbiddenEncoding,
        }),
    );
const xmlNode = <const F extends Schema.Struct.Fields>(fields: F, defaults: { readonly [K in keyof F]: F[K]['Type'] }) => {
    const struct = Schema.Struct({ '#value': XmlTextDefault, ...fields });
    return Schema.Union([struct, XmlText]).pipe(
        Schema.decodeTo(Schema.toType(struct), {
            decode: SchemaGetter.transform((value) => (Predicate.isString(value) ? { '#value': value, ...defaults } : value)),
            encode: SchemaGetter.forbiddenEncoding,
        }),
    );
};
const CoreModule = Schema.Struct({
    RegisterConnectionHandler: fn<(handler: Handler) => void>(),
    UnregisterConnectionHandler: fn<(handler: Handler) => void>(),
    ResolveApplicationSpecifier: fn<(partial: string) => string>(),
    IsApplicationRunning: fn<(specifier: string) => boolean>(),
});
const ProtocolModule = Schema.Struct({
    Connect: fn<(specifier: string, timeout: number) => Promise<unknown>>(),
    SetBreakpoints: fn<(specifier: string, placement: BreakpointSet) => Promise<void>>(),
    GetBreakpoints: fn<(specifier: string, engine: string) => Promise<unknown>>(),
    GetOrSetFrame: fn<(specifier: string, engine: string, get: boolean, frame: number) => Promise<unknown>>(),
    GetProperties: fn<(specifier: string, engine: string, options: { readonly object: string; readonly all: boolean; readonly max: number }) => Promise<unknown>>(),
    SendDebugCommand: fn<(specifier: string, engine: string, command: Command, options?: { readonly shutdown?: boolean }) => Promise<void>>(),
    Eval: fn<(specifier: string, engine: string, options: { readonly source: string; readonly debug: number; readonly file?: string; readonly breakpoints?: BreakpointSet }) => Promise<unknown>>(),
    DeliverDirectMessage: fn<(listener: Listener, xml: string) => void>(),
});
const isDirectMessage = Schema.is(Schema.Struct({ sender: Schema.String, body: Schema.String }));
const Engines = Schema.Struct({ engines: xmlList('engine', Schema.Struct({ '@name': XmlText })) });
const HostBreakpoints = Schema.Struct({ breakpoints: xmlList('breakpoint', Schema.Struct({ '@file': XmlText, '@line': Schema.Finite })) });
class Stopped extends Schema.Opaque<Stopped>()(
    Schema.Struct({
        '@engine': XmlTextDefault,
        stack: xmlList('frameinfo', XmlText).pipe(Schema.withDecodingDefaultTypeKey(Effect.sync(Array.empty))),
        error: Schema.OptionFromOptionalKey(xmlNode({ '@id': XmlTextDefault }, { '@id': '' })),
    }),
) {}
const Printed = xmlNode({ '@engine': XmlTextDefault }, { '@engine': '' });
const Renamed = Schema.Struct({ '@old': XmlTextDefault, '@new': XmlTextDefault });
const HostFrame = Schema.Struct({ '@type': Schema.String, '@file': XmlTextDefault, '@line': Schema.Finite.pipe(Schema.withDecodingDefaultKey(Effect.succeed(1))), '@name': Schema.OptionFromOptionalKey(XmlText), source: XmlTextDefault });
const Properties = xmlList(
    'property',
    Schema.Struct({
        '@name': Schema.String,
        '@type': Schema.String,
        '#value': XmlTextDefault,
        '@readonly': Schema.Literals(['true', 'false'])
            .transform([true, false])
            .pipe(Schema.withDecodingDefaultTypeKey(Effect.succeed(false))),
    }),
);
const Evaluated = Schema.Union([
    Schema.Struct({ _tag: Schema.tagDefaultOmit('Value'), value: Schema.Struct({ '#value': XmlTextDefault, '@type': Schema.String }) }),
    Schema.Struct({ _tag: Schema.tagDefaultOmit('Error'), error: xmlNode({ '@line': Schema.OptionFromOptionalKey(Schema.Int) }, { '@line': Option.none() }) }),
]).pipe(Schema.toTaggedUnion('_tag'));
const OptionalEvaluated = Schema.OptionFromUndefinedOr(Evaluated);
class Requested extends Schema.Opaque<Requested>()(Schema.Struct({ line: Schema.Int, condition: Schema.optionalKey(Schema.String), hitCondition: Schema.optionalKey(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0))), logMessage: Schema.optionalKey(Schema.String) })) {}
const DefaultFalse = Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)));
const Arguments = {
    initialize: Schema.Struct({ linesStartAt1: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))) }),
    attach: Schema.Struct({ specifier: Schema.String, engine: Schema.OptionFromOptionalKey(Schema.String) }),
    launch: Schema.Struct({ program: Schema.String, specifier: Schema.String, engine: Schema.OptionFromOptionalKey(Schema.String), stopOnEntry: DefaultFalse }),
    setBreakpoints: Schema.Struct({ source: Schema.Struct({ path: Schema.String }), breakpoints: Schema.Array(Requested).pipe(Schema.withDecodingDefaultKey(Effect.sync(Array.empty))) }),
    setExceptionBreakpoints: Schema.Struct({ filters: Schema.Array(Schema.String) }),
    stackTrace: Schema.Struct(Struct.Record(['startFrame', 'levels'], Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))))),
    scopes: Schema.Struct({ frameId: Schema.Int }),
    variables: Schema.Struct({ variablesReference: Schema.Int }),
    setVariable: Schema.Struct({ variablesReference: Schema.Int, name: Schema.String, value: Schema.String }),
    evaluate: Schema.Struct({ expression: Schema.String, frameId: Schema.OptionFromOptionalKey(Schema.Int) }),
    source: Schema.Struct({ sourceReference: Schema.Int }),
    disconnect: Schema.Struct({ terminateDebuggee: DefaultFalse }),
};
type HostMessage = Data.TaggedEnum<{ Break: { readonly body: unknown }; Print: { readonly body: unknown }; Renamed: { readonly body: unknown }; Ended: { readonly program: string; readonly result: Option.Option<typeof Evaluated.Type> } }>;
const HostMessage = Data.taggedEnum<HostMessage>();

// --- [SERVICES] ------------------------------------------------------------------------

class Engine extends Context.Service<Engine>()('@rasm/extendscript/debug-adapter.node/Engine', {
    make: Effect.fnUntraced(function* (emit: (event: DebugProtocol.Event) => void) {
        const [fs, path, folder, scope] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.String('EXTENDSCRIPT_DEBUG'), Effect.scope]);
        const required = createRequire(import.meta.url);
        const load = <S extends Schema.Top>(file: string, schema: S) => {
            const refused = HostError.refused(`Adobe ExtendScript debugger core ${file} under ${folder}`);
            return Effect.try({ try: (): unknown => required(path.join(folder, 'extension', 'dist', 'core', file)), catch: refused }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(schema)), Effect.catchTag('SchemaError', refused));
        };
        const [core, protocol, messages, state, nextBreakpointId, configured, frameLock] = yield* Effect.all([
            load('ESDCore.js', CoreModule),
            load('ESTK3DebuggingProtocol.js', ProtocolModule),
            Queue.unbounded<HostMessage>(),
            Ref.make<SessionState>({ host: Option.none(), firstLine: 1, breakpoints: Record.empty(), maps: Record.empty(), caught: false, frames: 0, stop: 'breakpoint', error: Option.none() }),
            Ref.make(1),
            Deferred.make<void>(),
            Semaphore.make(1),
        ]);
        const variables = new Handles<{ readonly frame: Option.Option<number>; readonly object: Option.Option<string>; readonly bindings: Option.Option<ReadonlySet<string>> }>();
        const sources = new Handles<string>();
        const enqueue =
            (build: (args: { readonly body: unknown }) => HostMessage) =>
            (body: unknown): void => {
                Queue.offerUnsafe(messages, build({ body }));
            };
        const listener: Listener = {
            OnESTKBreak: enqueue(HostMessage.Break),
            OnESTKPrint: enqueue(HostMessage.Print),
            OnESTKEngineName: enqueue(HostMessage.Renamed),
            OnESTKExit: Function.constVoid,
            OnESTKLaunchConnectRequest: Function.constVoid,
            OnESTKBreakConnectRequest: Function.constVoid,
        };
        const handler: Handler = {
            handleDebugProtocolMessage: (_, message) => {
                if (isDirectMessage(message) && Option.exists(Ref.getUnsafe(state).host, ({ specifier }) => message.sender.split('#')[0] === specifier)) {
                    protocol.DeliverDirectMessage(listener, message.body);
                }
                return true;
            },
        };
        const coreRefused = HostError.refused(`Adobe ExtendScript debugger core under ${folder}`);
        yield* Effect.acquireRelease(Effect.try({ try: () => core.RegisterConnectionHandler(handler), catch: coreRefused }), () => Effect.try({ try: () => core.UnregisterConnectionHandler(handler), catch: coreRefused }).pipe(Effect.ignore({ log: true })));

        const patch = (fields: Partial<SessionState>) => Ref.updateAndGet(state, (current) => ({ ...current, ...fields }));
        const end = patch({ host: Option.none(), frames: 0, error: Option.none() });
        const requireHost = Ref.get(state).pipe(Effect.map(Struct.get('host')), Effect.flatMap(Effect.fromOption(HostError.of({ _tag: 'Unavailable' }, 'ExtendScript engine for session'))));
        const withFrameLock = frameLock.withPermits(1);
        const selectFrame = Effect.fnUntraced(function* (frame: number) {
            const { specifier, engine } = yield* requireHost;
            return yield* query(`frame ${frame} of ${specifier}`, () => protocol.GetOrSetFrame(specifier, engine, false, frame), HostFrame);
        });
        const syncBreakpoints = (session: SessionState, specifier: string, engine: string) => invoke(`breakpoints of ${specifier}`, () => protocol.SetBreakpoints(specifier, buildBreakpointSet(session, engine)));
        const evaluateExpression = Effect.fnUntraced(function* (expression: string) {
            yield* Ref.get(state).pipe(
                Effect.filterOrFail(
                    ({ error }) => Option.isNone(error),
                    () => HostError.of({ _tag: 'Unavailable' }, 'evaluation at an ExtendScript exception stop')({ message: 'read scopes or exception to preserve the pending throw' }),
                ),
            );
            const { specifier, engine } = yield* requireHost;
            const outcome = yield* query(`evaluation in ${specifier}`, () => protocol.Eval(specifier, engine, { source: expression, debug: 0 }), OptionalEvaluated);
            const decoded = yield* Effect.fromOption(outcome, HostError.refused(`evaluation of ${expression} in ${specifier}`));
            return yield* Evaluated.match(decoded, {
                Value: ({ value }) => Effect.succeed({ value: value['#value'], type: value['@type'] }),
                Error: ({ error }) => HostError.thrown(`${expression}: ${error['#value']}`, error['@line'])(),
            });
        });
        const describeVariable = ({ frame, object, value, type }: { readonly frame: Option.Option<number>; readonly object: Option.Option<string>; readonly value: string; readonly type: string }) => ({
            value,
            type,
            variablesReference: LEAF_TYPES.has(type) ? 0 : variables.create({ frame, object, bindings: Option.none() }),
        });
        const resolveVariable = Effect.fnUntraced(function* (variablesReference: number) {
            const variable = yield* Effect.fromOption(Option.fromUndefinedOr(variables.get(variablesReference)), HostError.of({ _tag: 'Unavailable' }, `variables reference ${variablesReference} at stop`));
            yield* variable.frame.pipe(Option.map(selectFrame), Effect.transposeOption);
            return variable;
        });
        const connect = Effect.fnUntraced(function* (requested: string, engine: Option.Option<string>, mode: 'attach' | 'launch') {
            const specifier = yield* Effect.try({ try: () => core.ResolveApplicationSpecifier(requested), catch: HostError.refused(`application specifier ${requested}`) });
            yield* Effect.filterOrFail(Effect.try({ try: () => core.IsApplicationRunning(specifier), catch: HostError.refused(`running status of ${specifier}`) }), Predicate.isTruthy, () => HostError.of({ _tag: 'Unavailable' }, `running instance of ${specifier}`)());
            const { engines } = yield* query(`connection to ${specifier}`, () => protocol.Connect(specifier, 60), Engines);
            const names = Array.map(engines, Struct.get('@name'));
            const wanted = Option.getOrElse(engine, () => 'unset');
            const chosen = yield* Effect.fromOption(
                Option.match(engine, {
                    onNone: () => Option.filter(Array.head(names), () => names.length === 1),
                    onSome: Option.liftPredicate((name) => names.includes(name)),
                }),
                () => new Cause.IllegalArgumentError(`engine ${wanted}: ${specifier} runs ${names.join(', ')}`),
            );
            const host = { specifier, engine: chosen, mode };
            yield* patch({ host: Option.some(host) });
            yield* Effect.sync(() => emit(new InitializedEvent()));
            yield* Deferred.await(configured);
            return host;
        });
        const relay = HostMessage.$match({
            Break: Effect.fnUntraced(function* ({ body }) {
                const [decoded, { engine }] = yield* Effect.all([Schema.decodeUnknownEffect(Stopped)(body), requireHost]);
                if (decoded['@engine'] !== '' && decoded['@engine'] !== engine) {
                    return;
                }
                const session = yield* patch({ frames: decoded.stack.length, error: decoded.error });
                const reason = Option.isSome(decoded.error) ? 'exception' : session.stop;
                const hits = yield* selectFrame(0).pipe(
                    Effect.tapError(Effect.logWarning),
                    Effect.option,
                    Effect.when(Effect.succeed(reason === 'breakpoint' && session.frames > 0 && !Record.isEmptyReadonlyRecord(session.breakpoints))),
                    Effect.map((top) =>
                        top.pipe(
                            Option.flatten,
                            Option.map(({ '@file': file, '@line': at }) => Array.filter(Record.get(session.breakpoints, file).pipe(Option.getOrElse(Array.empty)), ({ line }) => Option.contains(hostLine(session, file, line), at))),
                            Option.filter((found) => found.length > 0),
                        ),
                    ),
                );
                const event: DebugProtocol.StoppedEvent = new StoppedEvent(reason, THREAD, decoded.error.pipe(Option.map(Struct.get('#value')), Option.getOrUndefined));
                yield* Effect.sync(() => emit(Option.match(hits, { onNone: () => event, onSome: (held) => Object.assign(event, { body: { ...event.body, hitBreakpointIds: Array.map(held, Struct.get('id')) } }) })));
            }, withFrameLock),
            Print: Effect.fnUntraced(function* ({ body }) {
                const [decoded, { engine }] = yield* Effect.all([Schema.decodeUnknownEffect(Printed)(body), requireHost]);
                yield* Effect.when(
                    Effect.sync(() => emit(new OutputEvent(decoded['#value'], 'console'))),
                    Effect.succeed(decoded['@engine'] === '' || decoded['@engine'] === engine),
                );
            }),
            Renamed: Effect.fnUntraced(function* ({ body }) {
                const [decoded, { host }] = yield* Effect.all([Schema.decodeUnknownEffect(Renamed)(body), Ref.get(state)]);
                yield* host.pipe(
                    Option.filter(({ engine }) => engine === decoded['@old']),
                    Option.map((held): Effect.Effect<unknown> =>
                        Option.match(
                            Option.liftPredicate(decoded['@new'], (engine) => engine.length > 0),
                            {
                                onSome: (engine) => patch({ host: Option.some({ ...held, engine }) }),
                                onNone: () =>
                                    Effect.andThen(
                                        end,
                                        Effect.when(
                                            Effect.sync(() => emit(new TerminatedEvent())),
                                            Effect.succeed(held.mode === 'attach'),
                                        ),
                                    ),
                            },
                        ),
                    ),
                    Effect.transposeOption,
                );
            }),
            Ended: Effect.fnUntraced(function* ({ program, result }) {
                const session = yield* end;
                const [output, isError] = Option.match(result, {
                    onNone: () => ['', false] as const,
                    onSome: Evaluated.match({
                        Value: ({ value }) => [value['@type'] === 'undefined' ? '' : `${value['#value']}\n`, false] as const,
                        Error: ({ error }) => [`${[program, ...Option.match(error['@line'], { onNone: Array.empty, onSome: (at) => [String(clientLine(session, program, at))] }), error['#value']].join(':')}\n`, true] as const,
                    }),
                });
                yield* Effect.sync(() => {
                    if (output.length > 0) {
                        emit(new OutputEvent(output, isError ? 'stderr' : 'stdout'));
                    }
                    emit(new ExitedEvent(isError ? 1 : 0));
                    emit(new TerminatedEvent());
                });
            }),
        });
        yield* Stream.fromQueue(messages).pipe(
            Stream.runForEach((message) => Effect.catchCause(relay(message), Effect.logError)),
            Effect.forkScoped,
        );

        const typed: { readonly [K in keyof typeof Arguments]: (args: (typeof Arguments)[K]['Type']) => Effect.Effect<unknown, Error> } = {
            initialize: Effect.fnUntraced(function* ({ linesStartAt1 }) {
                yield* patch({ firstLine: linesStartAt1 ? 1 : 0 });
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
            attach: ({ specifier, engine }) => Effect.asVoid(connect(specifier, engine, 'attach')),
            launch: Effect.fnUntraced(function* ({ program, specifier, engine, stopOnEntry }) {
                const source = yield* fs.readFileString(program);
                const total = source.length === 0 ? 0 : source.split('\n').length;
                const lowered = ['.jsx', '.jsxinc'].includes(path.extname(program).toLowerCase()) ? undefined : yield* ExtendScript.lower(source, program);
                const code = lowered === undefined ? source : lowered.code;
                const lineMap: LineMap = lowered === undefined ? { host: Option.liftPredicate(Number.between({ minimum: 1, maximum: total })), source: Function.identity } : buildLineMap(lowered.code, lowered.origin);
                yield* Ref.update(state, (current) => ({ ...current, maps: Record.set(current.maps, program, lineMap), stop: stopOnEntry ? ('entry' as const) : ('breakpoint' as const) }));
                const host = yield* connect(specifier, engine, 'launch');
                const session = yield* Ref.get(state);
                yield* query(`run of ${program} in ${host.specifier}`, () => protocol.Eval(host.specifier, host.engine, { file: program, source: code, debug: stopOnEntry ? 2 : 1, breakpoints: buildBreakpointSet(session, host.engine) }), OptionalEvaluated).pipe(
                    Effect.catch((error) => Effect.succeedSome(Evaluated.cases.Error.make({ error: { '#value': error.message, '@line': Option.none() } }))),
                    Effect.flatMap((result) => Queue.offer(messages, HostMessage.Ended({ program, result }))),
                    Effect.tapCause(Effect.logError),
                    Effect.forkIn(scope),
                );
            }),
            setBreakpoints: Effect.fnUntraced(function* ({ source, breakpoints }) {
                const first = yield* Ref.getAndUpdate(nextBreakpointId, (id) => id + breakpoints.length);
                const entries = Array.map(breakpoints, (breakpoint, index) => ({ ...breakpoint, id: first + index }));
                const session = yield* Ref.updateAndGet(state, (current) => ({ ...current, breakpoints: entries.length === 0 ? Record.remove(current.breakpoints, source.path) : Record.set(current.breakpoints, source.path, entries) }));
                const { specifier, engine } = yield* requireHost;
                yield* syncBreakpoints(session, specifier, engine);
                const { breakpoints: active } = yield* query(`breakpoints of ${specifier}`, () => protocol.GetBreakpoints(specifier, engine), HostBreakpoints);
                const placed = new Set(active.values().map((breakpoint) => `${breakpoint['@file']}:${breakpoint['@line']}`));
                return {
                    breakpoints: Array.map(entries, ({ id, line }): DebugProtocol.Breakpoint =>
                        Option.match(hostLine(session, source.path, line), {
                            onNone: () => ({ id, verified: false, line }),
                            onSome: (host) => ({ id, verified: placed.has(`${source.path}:${host}`), line: clientLine(session, source.path, host) }),
                        }),
                    ),
                };
            }),
            setExceptionBreakpoints: Effect.fnUntraced(function* ({ filters }) {
                const session = yield* patch({ caught: filters.includes(CAUGHT) });
                yield* session.host.pipe(
                    Option.map(({ specifier, engine }) => syncBreakpoints(session, specifier, engine)),
                    Effect.transposeOption,
                );
            }),
            stackTrace: Effect.fnUntraced(function* ({ startFrame, levels }) {
                const [{ specifier, engine }, session] = yield* Effect.all([requireHost, Ref.get(state)]);
                const count = Math.max(0, (levels === 0 ? session.frames : Math.min(session.frames, startFrame + levels)) - startFrame);
                return {
                    stackFrames: yield* Effect.forEach(
                        Array.makeBy(count, (offset) => startFrame + offset),
                        Effect.fnUntraced(function* (index: number) {
                            const frame = yield* query(`frame ${index} of ${specifier}`, () => protocol.GetOrSetFrame(specifier, engine, true, index), HostFrame);
                            const file = frame['@file'];
                            const name = Option.getOrElse(frame['@name'], () => '[anonymous]');
                            if (frame['@type'] !== 'script') {
                                return new StackFrame(index, name);
                            }
                            const onDisk = path.isAbsolute(file) && (yield* fs.exists(file));
                            return new StackFrame(index, name, onDisk ? new Source(path.basename(file), file) : new Source(file || `frame-${index}.jsx`, undefined, sources.create(frame.source)), clientLine(session, file, frame['@line']));
                        }),
                    ),
                    totalFrames: session.frames,
                };
            }, withFrameLock),
            scopes: Effect.fnUntraced(function* ({ frameId }) {
                const frame = yield* selectFrame(frameId);
                const bindings = Option.match(frame['@name'], {
                    onSome: Option.none<ReadonlySet<string>>,
                    onNone: () => {
                        const names = new Set<string>();
                        simple(
                            parse(frame.source, { ecmaVersion: 'latest' }),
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
                        return Option.some(names);
                    },
                });
                return {
                    scopes: [new Scope(Option.isSome(bindings) ? 'Script' : 'Local', variables.create({ frame: Option.some(frameId), object: Option.none(), bindings })), new Scope('Global', variables.create({ frame: Option.some(frameId), object: Option.some('$.global'), bindings: Option.none() }), true)],
                };
            }, withFrameLock),
            variables: Effect.fnUntraced(function* ({ variablesReference }) {
                const [{ specifier, engine }, { frame, object, bindings }] = yield* Effect.all([requireHost, resolveVariable(variablesReference)]);
                const target = Option.getOrElse(object, () => '');
                const properties = yield* query(`properties of ${target || 'frame'} in ${specifier}`, () => protocol.GetProperties(specifier, engine, { object: target, all: true, max: 100 }), Properties);
                const listed = Option.match(bindings, { onNone: () => properties, onSome: (names) => Array.filter(properties, (property) => names.has(property['@name'])) });
                return {
                    variables: listed.map((property) => {
                        const expression = propertyExpression(object, property['@name']);
                        return {
                            name: property['@name'],
                            evaluateName: expression,
                            ...describeVariable({ frame, object: Option.some(expression), value: property['#value'], type: property['@type'] }),
                            ...(property['@readonly'] ? { presentationHint: { attributes: ['readOnly'] } } : {}),
                        };
                    }),
                };
            }, withFrameLock),
            setVariable: Effect.fnUntraced(function* ({ variablesReference, name, value }) {
                const { frame, object } = yield* resolveVariable(variablesReference);
                const expression = propertyExpression(object, name);
                const result = yield* evaluateExpression(`${expression} = (${value})`);
                return describeVariable({ frame, object: Option.some(expression), ...result });
            }, withFrameLock),
            evaluate: Effect.fnUntraced(function* ({ expression, frameId }) {
                yield* frameId.pipe(Option.map(selectFrame), Effect.transposeOption);
                const result = yield* evaluateExpression(expression);
                const { type, variablesReference } = describeVariable({ frame: frameId, object: Option.some(`(${expression})`), ...result });
                return { result: result.value, type, variablesReference };
            }, withFrameLock),
            source: ({ sourceReference }) => Effect.succeed({ content: sources.get(sourceReference, '') }),
            disconnect: Effect.fnUntraced(function* ({ terminateDebuggee }) {
                const session = yield* Ref.get(state);
                yield* session.host.pipe(
                    Option.map(({ specifier, engine }) =>
                        terminateDebuggee
                            ? invoke(`halt in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, 'halt', { shutdown: true }))
                            : Effect.andThen(
                                  syncBreakpoints({ ...session, breakpoints: Record.empty(), caught: false }, specifier, engine),
                                  Effect.when(
                                      invoke(`continue in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, 'continue', { shutdown: true })),
                                      Effect.succeed(session.frames > 0),
                                  ),
                              ),
                    ),
                    Effect.transposeOption,
                );
            }),
        };
        const parameterless: Record.ReadonlyRecord<string, Effect.Effect<unknown, Error>> = {
            configurationDone: Deferred.succeed(configured, undefined).pipe(Effect.asVoid),
            threads: Effect.map(requireHost, ({ engine }) => ({ threads: [new Thread(THREAD, engine)] })),
            exceptionInfo: Ref.get(state).pipe(
                Effect.flatMap(({ error }) => Effect.fromOption(error, () => new Cause.NoSuchElementError('exception at stop'))),
                Effect.map((exception) => ({ exceptionId: exception['@id'], description: exception['#value'], breakMode: 'always' })),
            ),
            ...Record.map(
                RESUME_COMMANDS,
                Effect.fnUntraced(function* ([command, stop]: readonly [Command, Stop]) {
                    const { specifier, engine } = yield* requireHost;
                    yield* invoke(`${command} in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, command));
                    yield* patch({ stop, frames: 0, error: Option.none() });
                    yield* Effect.sync(() => {
                        variables.reset();
                        sources.reset();
                    });
                }, withFrameLock),
            ),
        };
        const runTyped =
            <K extends keyof typeof Arguments>(key: K) =>
            (args: unknown) =>
                Effect.flatMap(Schema.decodeUnknownEffect(Arguments[key])(args), (decoded) => typed[key](decoded));
        const handlers: Record.ReadonlyRecord<string, (args: unknown) => Effect.Effect<unknown, Error>> = { ...Record.map(parameterless, Function.constant), ...Record.map(typed, (_handler, key) => runTyped(key)) };
        return {
            dispatch: (request: DebugProtocol.Request) =>
                Effect.fromOption(Record.get(handlers, request.command), () => new Cause.IllegalArgumentError(`request ${request.command}: unsupported`)).pipe(
                    Effect.flatMap((handle) => handle(request.arguments ?? {})),
                    Effect.withSpan(request.command),
                ),
        };
    }),
}) {
    static readonly layer = (emit: (event: DebugProtocol.Event) => void) => Layer.effect(this, this.make(emit));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const quote = Schema.encodeSync(Schema.fromJsonString(Schema.String));
const propertyExpression = (object: Option.Option<string>, name: string) => Option.match(object, { onNone: () => name, onSome: (prefix) => `${prefix}[${quote(name)}]` });
const invoke = <A>(subject: string, run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: HostError.refused(subject) });
const query = <S extends Schema.Top>(subject: string, run: () => Promise<unknown>, schema: S) => invoke(subject, run).pipe(Effect.flatMap(Schema.decodeUnknownEffect(schema)));
const hostLine = ({ maps, firstLine }: SessionState, file: string, line: number) => Option.match(Record.get(maps, file), { onNone: () => Option.some<number>, onSome: Struct.get('host') })(line - firstLine + 1);
const clientLine = ({ maps, firstLine }: SessionState, file: string, host: number) => Option.match(Record.get(maps, file), { onNone: () => host, onSome: (map) => map.source(host) }) - 1 + firstLine;
const buildBreakpointSet = (session: SessionState, engine: string) => ({
    '@engine': engine,
    '@flags': session.caught ? 0 : 1024,
    breakpoint: Record.collect(session.breakpoints, (file, requested) =>
        Array.filterMap(requested, ({ line, condition, hitCondition, logMessage }) =>
            Option.match(hostLine(session, file, line), {
                onNone: () => Result.failVoid,
                onSome: (target) => {
                    const parts = logMessage?.split(/\{(?<expression>[^{}]*)\}/u).map((part, index) => (index % 2 === 0 ? quote(part) : `(${part})`));
                    const expressions = [...(condition !== undefined && condition.length > 0 ? [parts === undefined ? condition : `(${condition})`] : []), ...(parts === undefined ? [] : [`($.writeln(${parts.join(' + ')}), false)`])];
                    return Result.succeed({
                        '@file': file,
                        '@line': target,
                        '@enabled': true as const,
                        ...(expressions.length > 0 ? { '#value': expressions.join(' && ') } : {}),
                        ...(hitCondition === undefined ? {} : { '@hits': hitCondition, '@count': 0 as const }),
                    });
                },
            }),
        ),
    ).flat(),
});
const buildLineMap = (code: string, origin: (line: number) => Option.Option<number>) => {
    const pairs = Array.sort(Array.getSomes(Array.makeBy(code.split('\n').length, (index) => Option.map(origin(index + 1), (line) => ({ host: index + 1, line })))), Order.Struct({ line: Order.Number, host: Order.Number }));
    return { host: (line: number) => Array.findFirst(pairs, (pair) => pair.line >= line).pipe(Option.map(Struct.get('host'))), source: (host: number) => Option.getOrElse(origin(host), () => host) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

class ExtendScriptDebugSession extends DebugSession {
    static readonly start = () => DebugSession.run(ExtendScriptDebugSession);
    readonly #runtime = Engine.layer((event) => {
        this.sendEvent(event);
    }).pipe(Layer.provideMerge([layer, Layer.succeed(Logger.LogToStderr, true)]), ManagedRuntime.make);
    protected override dispatchRequest(request: DebugProtocol.Request): void {
        this.#runtime.runCallback(
            Engine.use((engine) => engine.dispatch(request)),
            {
                onExit: (exit) => {
                    this.sendResponse(
                        Exit.match(exit, {
                            onSuccess: (body) => Object.assign(new Response(request), { body }),
                            onFailure: (cause) =>
                                new Response(
                                    request,
                                    cause.pipe(
                                        Cause.squash,
                                        Option.liftPredicate(Error.isError),
                                        Option.map(Struct.get('message')),
                                        Option.filter((message) => message.length > 0),
                                        Option.getOrElse(() => Cause.pretty(cause)),
                                    ),
                                ),
                        }),
                    );
                    if (request.command === 'disconnect') {
                        this.shutdown();
                    }
                },
            },
        );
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
