import { createRequire } from 'node:module';
import { layer } from '@effect/platform-node/NodeServices';
import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { DebugSession, Event, ExitedEvent, Handles, InitializedEvent, OutputEvent, Response, Scope, Source, StackFrame, TerminatedEvent, Thread } from '@vscode/debugadapter';
import type { DebugProtocol } from '@vscode/debugprotocol';
import { parse } from 'acorn-loose';
import { base, simple } from 'acorn-walk';
import { Array, Cause, Context, Deferred, Effect, Exit, FileSystem, Formatter, Function, Iterable, Layer, Logger, ManagedRuntime, Option, Order, Path, Predicate, Queue, Record, Ref, Schema, SchemaGetter, Semaphore, Stream, Struct } from 'effect';
import { lower } from '#/lower';

// --- [VALUES] --------------------------------------------------------------------------

const caughtExceptions = { filter: 'caught', label: 'Caught exceptions', default: false } satisfies DebugProtocol.ExceptionBreakpointsFilter;
const LEAF_TYPES = new Set(['undefined', 'null', 'boolean', 'number', 'string', 'error', 'Function']);
const THREAD = 1;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [STATE]

interface SessionState {
    readonly host: Option.Option<{ readonly specifier: string; readonly engine: string; readonly mode: 'attach' | 'launch' }>;
    readonly firstLine: number;
    readonly breakpoints: Record.ReadonlyRecord<string, readonly (typeof SourceBreakpoint.Type & { readonly id: number })[]>;
    readonly maps: Record.ReadonlyRecord<string, ReturnType<typeof buildLineMap>>;
    readonly caught: boolean;
    readonly frames: number;
    readonly stop: 'entry' | 'breakpoint' | 'step' | 'pause';
    readonly error: (typeof Stopped.Type)['error'];
}
type BreakpointSet = ReturnType<typeof buildBreakpointSet>;

// --- [CORE]

interface Handler {
    readonly handleDebugProtocolMessage: (reason: number, message: unknown) => boolean;
}
type Listener = Record<'OnESTKBreak' | 'OnESTKPrint' | 'OnESTKExit' | 'OnESTKEngineName' | 'OnESTKLaunchConnectRequest' | 'OnESTKBreakConnectRequest', (body: unknown) => void>;
const fn = <F extends (...args: never[]) => unknown>() => Schema.declare<F>((value): value is F => Predicate.isFunction(value));
const CoreModule = Schema.Struct({ RegisterConnectionHandler: fn<(handler: Handler) => void>(), UnregisterConnectionHandler: fn<(handler: Handler) => void>(), ResolveApplicationSpecifier: fn<(partial: string) => string>(), IsApplicationRunning: fn<(specifier: string) => boolean>() });
const ProtocolModule = Schema.Struct({
    Connect: fn<(specifier: string, timeout: number) => Promise<unknown>>(),
    SetBreakpoints: fn<(specifier: string, placement: BreakpointSet) => Promise<void>>(),
    GetBreakpoints: fn<(specifier: string, engine: string) => Promise<unknown>>(),
    GetBreak: fn<(specifier: string, engine: string) => Promise<unknown>>(),
    GetOrSetFrame: fn<(specifier: string, engine: string, get: boolean, frame: number) => Promise<unknown>>(),
    GetProperties: fn<(specifier: string, engine: string, options: { readonly object: string; readonly all: boolean; readonly max: number }) => Promise<unknown>>(),
    SendDebugCommand: fn<(specifier: string, engine: string, command: 'continue' | 'break' | 'halt' | 'stepover' | 'stepinto' | 'stepout', options?: { readonly shutdown?: boolean }) => Promise<void>>(),
    Eval: fn<(specifier: string, engine: string, options: { readonly source: string; readonly debug: number; readonly file?: string; readonly breakpoints?: BreakpointSet }) => Promise<unknown>>(),
    DeliverDirectMessage: fn<(listener: Listener, xml: string) => void>(),
});

// --- [XML]

const XmlText = Schema.Union([Schema.String, Schema.Finite, Schema.Boolean]).pipe(Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform(String), encode: SchemaGetter.forbiddenEncoding }));
const XmlTextDefault = XmlText.pipe(Schema.withDecodingDefaultKey(Effect.succeed('')));
const XmlName = XmlTextDefault.pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate((text: string) => text.length > 0)), encode: SchemaGetter.forbiddenEncoding }));
const xmlList = <K extends string, S extends Schema.Top>(key: K, element: S) =>
    Schema.Union([Schema.Literal(''), Schema.Record(Schema.Literal(key), Schema.ArrayEnsure(element).pipe(Schema.withDecodingDefaultTypeKey(Effect.sync(Array.empty))))]).pipe(
        Schema.decodeTo(element.pipe(Schema.toType, Schema.Array), { decode: SchemaGetter.transform((container) => (container === '' ? Array.empty() : container[key])), encode: SchemaGetter.forbiddenEncoding }),
    );
const xmlNode = <const F extends Schema.Struct.Fields>(fields: F, defaults: { readonly [K in keyof F]: F[K]['Type'] }) => {
    const struct = Schema.Struct({ '#value': XmlTextDefault, ...fields });
    return Schema.Union([struct, XmlText]).pipe(Schema.decodeTo(Schema.toType(struct), { decode: SchemaGetter.transform((value) => (Predicate.isString(value) ? { '#value': value, ...defaults } : value)), encode: SchemaGetter.forbiddenEncoding }));
};

const Engines = Schema.Struct({ engines: xmlList('engine', Schema.Struct({ '@name': XmlText })) });
const HostBreakpoints = Schema.Struct({ breakpoints: xmlList('breakpoint', Schema.Struct({ '@file': XmlText, '@line': Schema.Finite })) });
const Stopped = Schema.Struct({ '@engine': XmlName, stack: xmlList('frameinfo', XmlText).pipe(Schema.withDecodingDefaultTypeKey(Effect.sync(Array.empty))), error: Schema.OptionFromOptionalKey(xmlNode({ '@id': XmlTextDefault }, { '@id': '' })) });
const Renamed = Schema.Struct({ '@old': XmlTextDefault, '@new': XmlName });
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

// --- [REQUESTS]

const SourceBreakpoint = Schema.Struct({ line: Schema.Int, condition: Schema.optionalKey(Schema.String), hitCondition: Schema.optionalKey(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0))), logMessage: Schema.optionalKey(Schema.String) });
const Target = Schema.Struct({ specifier: Schema.String, engine: Schema.OptionFromOptionalKey(Schema.String) });
const DefaultFalse = Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)));
const Arguments = {
    initialize: Schema.Struct({ linesStartAt1: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))) }),
    launch: Schema.Struct({ ...Target.fields, program: Schema.String, stopOnEntry: DefaultFalse }),
    setBreakpoints: Schema.Struct({ source: Schema.Struct({ path: Schema.String }), breakpoints: Schema.Array(SourceBreakpoint).pipe(Schema.withDecodingDefaultKey(Effect.sync(Array.empty))) }),
    setExceptionBreakpoints: Schema.Struct({ filters: Schema.Array(Schema.String) }),
    stackTrace: Schema.Struct(Struct.Record(['startFrame', 'levels'], Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))))),
    source: Schema.Struct({ sourceReference: Schema.Int }),
    scopes: Schema.Struct({ frameId: Schema.Int }),
    variables: Schema.Struct({ variablesReference: Schema.Int }),
    setVariable: Schema.Struct({ variablesReference: Schema.Int, name: Schema.String, value: Schema.String }),
    evaluate: Schema.Struct({ expression: Schema.String, frameId: Schema.OptionFromOptionalKey(Schema.Int) }),
    disconnect: Schema.Struct({ terminateDebuggee: DefaultFalse }),
};

// --- [SESSION]

class RequestDispatcher extends Context.Service<RequestDispatcher>()('@rasm/extendscript/debug-adapter/RequestDispatcher', {
    make: Effect.fnUntraced(function* (folder: string, emit: (event: DebugProtocol.Event) => void) {
        const [fs, path, scope] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.scope]);
        const required = createRequire(import.meta.url);
        const load = <S extends Schema.Top>(file: string, schema: S) => {
            const refused = ObjectModelError.refused(`Adobe ExtendScript debugger core ${file} under ${folder}`);
            return Effect.try({ try: (): unknown => required(path.join(folder, 'extension', 'dist', 'core', file)), catch: refused }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(schema)), Effect.catchTag('SchemaError', refused));
        };
        const [core, protocol, relays, state, nextBreakpointId, configured, frameLock] = yield* Effect.all([
            load('ESDCore.js', CoreModule),
            load('ESTK3DebuggingProtocol.js', ProtocolModule),
            Queue.unbounded<Effect.Effect<unknown, Error>>(),
            Ref.make<SessionState>({ host: Option.none(), firstLine: 1, breakpoints: Record.empty(), maps: Record.empty(), caught: false, frames: 0, stop: 'breakpoint', error: Option.none() }),
            Ref.make(1),
            Deferred.make<void>(),
            Semaphore.make(1),
        ]);
        const variables = new Handles<{ readonly frame: Option.Option<number>; readonly object: string; readonly bindings: Option.Option<ReadonlySet<string>> }>();
        const sources = new Handles<string>();

        const send = (...events: readonly DebugProtocol.Event[]) =>
            Effect.sync(() => {
                events.forEach((event) => {
                    emit(event);
                });
            });
        const patch = (fields: Partial<SessionState>) => Ref.updateAndGet(state, (current) => ({ ...current, ...fields }));
        const end = patch({ host: Option.none(), frames: 0, error: Option.none() });
        const requireHost = Ref.get(state).pipe(Effect.map(Struct.get('host')), Effect.flatMap(Effect.fromOption(ObjectModelError.unavailable('ExtendScript engine for session'))));
        const isOwn = (named: Option.Option<string>) => Effect.map(requireHost, ({ engine }) => Option.getOrElse(named, () => engine) === engine);
        const withFrameLock = frameLock.withPermits(1);
        const selectFrame = Effect.fnUntraced(function* (frame: number) {
            const { specifier, engine } = yield* requireHost;
            return yield* query(`frame ${frame} of ${specifier}`, () => protocol.GetOrSetFrame(specifier, engine, false, frame), HostFrame);
        });
        const syncBreakpoints = (session: SessionState) =>
            session.host.pipe(
                Option.toArray,
                Effect.forEach(({ specifier, engine }) => invoke(`breakpoints of ${specifier}`, () => protocol.SetBreakpoints(specifier, buildBreakpointSet(session, engine))), { discard: true }),
            );
        const evaluateExpression = Effect.fnUntraced(function* (expression: string) {
            yield* Ref.get(state).pipe(Effect.filterOrFail(({ error }) => Option.isNone(error), ObjectModelError.unavailable('evaluation at an ExtendScript exception stop, read scopes or exception to preserve the pending throw')));
            const { specifier, engine } = yield* requireHost;
            const outcome = yield* query(`evaluation in ${specifier}`, () => protocol.Eval(specifier, engine, { source: expression, debug: 0 }), OptionalEvaluated);
            const decoded = yield* Effect.fromOption(outcome, ObjectModelError.refused(`evaluation of ${expression} in ${specifier}`));
            return yield* Evaluated.match(decoded, { Value: ({ value }) => Effect.succeed({ value: value['#value'], type: value['@type'] }), Error: ({ error }) => ObjectModelError.thrown(`${expression}: ${error['#value']}`, error['@line'])() });
        });
        const describe = ({ frame, object, value, type }: { readonly frame: Option.Option<number>; readonly object: string; readonly value: string; readonly type: string }) => ({ value, type, variablesReference: LEAF_TYPES.has(type) ? 0 : variables.create({ frame, object, bindings: Option.none() }) });
        const resolveVariable = Effect.fnUntraced(function* (reference: number) {
            const variable = yield* Effect.fromNullishOr(variables.get(reference)).pipe(Effect.mapError(ObjectModelError.unavailable(`variables reference ${reference} at stop`)));
            yield* variable.frame.pipe(Option.toArray, Effect.forEach(selectFrame));
            return variable;
        });

        const stopped = Effect.fnUntraced(function* ({ stack, error }: typeof Stopped.Type) {
            const session = yield* patch({ frames: stack.length, error });
            const reason = Option.match(error, { onNone: () => session.stop, onSome: () => 'exception' });
            const top = reason === 'breakpoint' && stack.length > 0 && !Record.isEmptyReadonlyRecord(session.breakpoints) ? yield* selectFrame(0).pipe(Effect.tapError(Effect.logWarning), Effect.option) : Option.none();
            const hits = Option.toArray(top).flatMap(({ '@file': file, '@line': at }) => (session.breakpoints[file] ?? []).filter(({ line }) => Option.contains(hostLine(session, file, line), at)));
            yield* send(new Event('stopped', { reason, threadId: THREAD, ...Record.getSomes({ text: Option.map(error, Struct.get('#value')) }), ...(hits.length > 0 && { hitBreakpointIds: hits.map(Struct.get('id')) }) } satisfies DebugProtocol.StoppedEvent['body']));
        }, withFrameLock);
        const renamed = Effect.fnUntraced(function* ({ '@old': old, '@new': name }: typeof Renamed.Type) {
            const { host } = yield* Ref.get(state);
            yield* host.pipe(
                Option.filter(({ engine }) => engine === old),
                Option.toArray,
                Effect.forEach((held): Effect.Effect<unknown> => Option.match(name, { onSome: (engine) => patch({ host: Option.some({ ...held, engine }) }), onNone: () => Effect.andThen(end, held.mode === 'attach' ? send(new TerminatedEvent()) : Effect.void) })),
            );
        });
        const ended = Effect.fnUntraced(function* (program: string, result: typeof OptionalEvaluated.Type) {
            const session = yield* end;
            const [output, exitCode] = Option.match(result, {
                onNone: () => [[], 0] as const,
                onSome: Evaluated.match({
                    Value: ({ value }) => [value['@type'] === 'undefined' ? [] : [new OutputEvent(`${value['#value']}\n`, 'stdout')], 0] as const,
                    Error: ({ error }) => [[new OutputEvent(`${[program, ...Option.toArray(error['@line']).map((at) => clientLine(session, program, at)), error['#value']].join(':')}\n`, 'stderr')], 1] as const,
                }),
            });
            yield* send(...output, new ExitedEvent(exitCode), new TerminatedEvent());
        });
        const relay =
            <A>(decode: (body: unknown) => Effect.Effect<A, Error>, report: (message: A) => Effect.Effect<unknown, Error>) =>
            (body: unknown): void => {
                Queue.offerUnsafe(relays, Effect.flatMap(decode(body), report));
            };
        const listener: Listener = {
            OnESTKBreak: relay(decodeStop, (stop) => Effect.when(stopped(stop), isOwn(stop['@engine']))),
            OnESTKPrint: relay(decodeOutput, (output) => Effect.when(send(new OutputEvent(output['#value'], 'console')), isOwn(output['@engine']))),
            OnESTKEngineName: relay(decodeRename, renamed),
            OnESTKExit: Function.constVoid,
            OnESTKLaunchConnectRequest: Function.constVoid,
            OnESTKBreakConnectRequest: Function.constVoid,
        };
        const handler: Handler = {
            handleDebugProtocolMessage: (_, message) => {
                const { host } = Ref.getUnsafe(state);
                decodeMessage(message)
                    .pipe(
                        Option.filter(({ sender }) => Option.exists(host, ({ specifier }) => sender.split('#', 1)[0] === specifier)),
                        Option.toArray,
                    )
                    .forEach(({ body }) => {
                        protocol.DeliverDirectMessage(listener, body);
                    });
                return true;
            },
        };
        const coreRefused = ObjectModelError.refused(`Adobe ExtendScript debugger core under ${folder}`);
        yield* Effect.acquireRelease(Effect.try({ try: () => core.RegisterConnectionHandler(handler), catch: coreRefused }), () => Effect.try({ try: () => core.UnregisterConnectionHandler(handler), catch: coreRefused }).pipe(Effect.ignore({ log: true })));
        yield* Stream.fromQueue(relays).pipe(
            Stream.runForEach((report) => Effect.catchCause(report, Effect.logError)),
            Effect.forkScoped,
        );

        const connect = Effect.fnUntraced(function* ({ specifier: requested, engine }: typeof Target.Type, mode: 'attach' | 'launch') {
            const specifier = yield* Effect.try({ try: () => core.ResolveApplicationSpecifier(requested), catch: ObjectModelError.refused(`application specifier ${requested}`) });
            yield* Effect.filterOrFail(Effect.try({ try: () => core.IsApplicationRunning(specifier), catch: ObjectModelError.refused(`running status of ${specifier}`) }), Predicate.isTruthy, ObjectModelError.unavailable(`running instance of ${specifier}`));
            const { engines } = yield* query(`connection to ${specifier}`, () => protocol.Connect(specifier, 60), Engines);
            const host = { specifier, engine: yield* lookup(Array.map(engines, Struct.get('@name')), { subject: `engine of ${specifier}`, name: Option.getOrUndefined(engine), names: Array.of }), mode };
            yield* patch({ host: Option.some(host) });
            yield* send(new InitializedEvent());
            yield* Deferred.await(configured);
            return host;
        });
        const requests: Record.ReadonlyRecord<string, (args: unknown) => Effect.Effect<unknown, Error>> = {
            initialize: accept(Arguments.initialize, ({ linesStartAt1 }) =>
                Effect.as(patch({ firstLine: linesStartAt1 ? 1 : 0 }), {
                    supportsConfigurationDoneRequest: true,
                    supportsConditionalBreakpoints: true,
                    supportsHitConditionalBreakpoints: true,
                    supportsLogPoints: true,
                    supportsSetVariable: true,
                    supportsExceptionInfoRequest: true,
                    supportTerminateDebuggee: true,
                    exceptionBreakpointFilters: [caughtExceptions],
                } satisfies DebugProtocol.Capabilities),
            ),
            configurationDone: () => configured.pipe(Deferred.succeed<void>(undefined), Effect.asVoid),
            attach: accept(
                Target,
                Effect.fnUntraced(function* (target) {
                    const { specifier, engine } = yield* connect(target, 'attach');
                    yield* query(`stop of ${engine} in ${specifier}`, () => protocol.GetBreak(specifier, engine), Stopped).pipe(
                        Effect.tap((stop) => Effect.when(Queue.offer(relays, stopped(stop)), Effect.succeed(stop.stack.length > 0))),
                        Effect.ignore,
                    );
                }),
            ),
            launch: accept(
                Arguments.launch,
                Effect.fnUntraced(function* ({ program, stopOnEntry, ...target }) {
                    const source = yield* fs.readFileString(program);
                    const { code, origin } = ['.jsx', '.jsxinc'].includes(path.extname(program).toLowerCase()) ? { code: source, origin: Option.some<number> } : yield* lower(source, { filename: program });
                    yield* Ref.update(state, (current) => ({ ...current, maps: Record.set(current.maps, program, buildLineMap(code, origin)), stop: stopOnEntry ? ('entry' as const) : ('breakpoint' as const) }));
                    const { specifier, engine } = yield* connect(target, 'launch');
                    const session = yield* Ref.get(state);
                    yield* query(`run of ${program} in ${specifier}`, () => protocol.Eval(specifier, engine, { file: program, source: code, debug: stopOnEntry ? 2 : 1, breakpoints: buildBreakpointSet(session, engine) }), OptionalEvaluated).pipe(
                        Effect.catch((error) => Effect.succeedSome(Evaluated.cases.Error.make({ error: { '#value': error.message, '@line': Option.none() } }))),
                        Effect.flatMap((result) => Queue.offer(relays, ended(program, result))),
                        Effect.tapCause(Effect.logError),
                        Effect.forkIn(scope),
                    );
                }),
            ),
            setBreakpoints: accept(
                Arguments.setBreakpoints,
                Effect.fnUntraced(function* ({ source: { path: file }, breakpoints }) {
                    const first = yield* Ref.getAndUpdate(nextBreakpointId, (id) => id + breakpoints.length);
                    const entries = breakpoints.map((breakpoint, index) => ({ ...breakpoint, id: first + index }));
                    const session = yield* Ref.updateAndGet(state, (current) => ({ ...current, breakpoints: entries.length === 0 ? Record.remove(current.breakpoints, file) : Record.set(current.breakpoints, file, entries) }));
                    const { specifier, engine } = yield* requireHost;
                    yield* syncBreakpoints(session);
                    const held = yield* query(`breakpoints of ${specifier}`, () => protocol.GetBreakpoints(specifier, engine), HostBreakpoints);
                    const active = new Set(held.breakpoints.filter((breakpoint) => breakpoint['@file'] === file).map(Struct.get('@line')));
                    return { breakpoints: entries.map(({ id, line }) => Option.match(hostLine(session, file, line), { onNone: () => ({ id, verified: false, line }), onSome: (host) => ({ id, verified: active.has(host), line: clientLine(session, file, host) }) })) } satisfies DebugProtocol.SetBreakpointsResponse['body'];
                }),
            ),
            setExceptionBreakpoints: accept(Arguments.setExceptionBreakpoints, ({ filters }) => Effect.flatMap(patch({ caught: filters.includes(caughtExceptions.filter) }), syncBreakpoints)),
            threads: () => Effect.map(requireHost, ({ engine }) => ({ threads: [new Thread(THREAD, engine)] })),
            exceptionInfo: () =>
                Ref.get(state).pipe(
                    Effect.flatMap(({ error }) => Effect.fromOption(error, ObjectModelError.unavailable('exception at stop'))),
                    Effect.map((error) => ({ exceptionId: error['@id'], description: error['#value'], breakMode: 'always' }) satisfies DebugProtocol.ExceptionInfoResponse['body']),
                ),
            stackTrace: accept(
                Arguments.stackTrace,
                Effect.fnUntraced(function* ({ startFrame, levels }) {
                    const [{ specifier, engine }, session] = yield* Effect.all([requireHost, Ref.get(state)]);
                    const stackFrames = yield* Effect.forEach(
                        Array.fromIterable(Iterable.take(Iterable.range(0), session.frames)).slice(startFrame, levels === 0 ? undefined : startFrame + levels),
                        Effect.fnUntraced(function* (index) {
                            const { '@file': file, '@line': at, '@name': named, '@type': type, source } = yield* query(`frame ${index} of ${specifier}`, () => protocol.GetOrSetFrame(specifier, engine, true, index), HostFrame);
                            const name = Option.getOrElse(named, () => '[anonymous]');
                            const onDisk = path.isAbsolute(file) && (yield* fs.exists(file));
                            return type === 'script' ? new StackFrame(index, name, onDisk ? new Source(path.basename(file), file) : new Source(file || `frame-${index}.jsx`, undefined, sources.create(source)), clientLine(session, file, at)) : new StackFrame(index, name);
                        }),
                    );
                    return { stackFrames, totalFrames: session.frames };
                }, withFrameLock),
            ),
            source: accept(Arguments.source, ({ sourceReference }) => Effect.succeed({ content: sources.get(sourceReference, '') })),
            scopes: accept(
                Arguments.scopes,
                Effect.fnUntraced(function* ({ frameId }) {
                    const { '@name': name, source } = yield* selectFrame(frameId);
                    const frame = Option.some(frameId);
                    const [local, bindings] = Option.match(name, { onNone: () => ['Script', Option.some(declaredNames(source))] as const, onSome: () => ['Local', Option.none()] as const });
                    return { scopes: [new Scope(local, variables.create({ frame, object: '', bindings })), new Scope('Global', variables.create({ frame, object: '$.global', bindings: Option.none() }), true)] };
                }, withFrameLock),
            ),
            variables: accept(
                Arguments.variables,
                Effect.fnUntraced(function* ({ variablesReference }) {
                    const [{ specifier, engine }, { frame, object, bindings }] = yield* Effect.all([requireHost, resolveVariable(variablesReference)]);
                    const properties = yield* query(`properties of ${object || 'frame'} in ${specifier}`, () => protocol.GetProperties(specifier, engine, { object, all: true, max: 2 ** 31 - 1 }), Properties);
                    return {
                        variables: properties
                            .filter(({ '@name': name }) => Option.match(bindings, { onNone: Function.constTrue, onSome: (names) => names.has(name) }))
                            .map(({ '@name': name, '@type': type, '@readonly': readOnly, '#value': value }) => {
                                const evaluateName = propertyExpression(object, name);
                                return { name, evaluateName, ...describe({ frame, object: evaluateName, value, type }), ...(readOnly && { presentationHint: { attributes: ['readOnly'] } }) };
                            }),
                    } satisfies DebugProtocol.VariablesResponse['body'];
                }, withFrameLock),
            ),
            setVariable: accept(
                Arguments.setVariable,
                Effect.fnUntraced(function* ({ variablesReference, name, value }) {
                    const held = yield* resolveVariable(variablesReference);
                    const object = propertyExpression(held.object, name);
                    return describe({ frame: held.frame, object, ...(yield* evaluateExpression(`${object} = (${value})`)) });
                }, withFrameLock),
            ),
            evaluate: accept(
                Arguments.evaluate,
                Effect.fnUntraced(function* ({ expression, frameId }) {
                    yield* frameId.pipe(Option.toArray, Effect.forEach(selectFrame));
                    const { value, ...described } = describe({ frame: frameId, object: `(${expression})`, ...(yield* evaluateExpression(expression)) });
                    return { result: value, ...described };
                }, withFrameLock),
            ),
            disconnect: accept(
                Arguments.disconnect,
                Effect.fnUntraced(function* ({ terminateDebuggee }) {
                    const session = yield* Ref.get(state);
                    const command = terminateDebuggee ? 'halt' : 'continue';
                    yield* Effect.when(syncBreakpoints({ ...session, breakpoints: Record.empty(), caught: false }), Effect.succeed(!terminateDebuggee));
                    yield* Effect.forEach(terminateDebuggee || session.frames > 0 ? Option.toArray(session.host) : [], ({ specifier, engine }) => invoke(`${command} in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, command, { shutdown: true })));
                }),
            ),
            ...Record.map({ continue: ['continue', 'breakpoint'], next: ['stepover', 'step'], stepIn: ['stepinto', 'step'], stepOut: ['stepout', 'step'], pause: ['break', 'pause'] } as const, ([command, stop]) =>
                Effect.fnUntraced(function* () {
                    const { specifier, engine } = yield* requireHost;
                    yield* invoke(`${command} in ${specifier}`, () => protocol.SendDebugCommand(specifier, engine, command));
                    yield* patch({ stop, frames: 0, error: Option.none() });
                    variables.reset();
                    sources.reset();
                }, withFrameLock),
            ),
        };
        return {
            dispatch: ({ command, arguments: args = {} }: DebugProtocol.Request) =>
                Effect.fromOption(Record.get(requests, command), () => SearchError.from({ _tag: 'Missing' }, 'debug request', { query: command, candidates: Record.keys(requests) })()).pipe(
                    Effect.flatMap((answer) => answer(args)),
                    Effect.withSpan(command),
                ),
        };
    }),
}) {}

class ExtendScriptDebugAdapter extends DebugSession {
    static readonly start = (options: ConstructorParameters<typeof ExtendScriptDebugAdapter>[0]) => {
        DebugSession.run(
            class extends ExtendScriptDebugAdapter {
                constructor() {
                    super(options);
                }
            },
        );
    };
    readonly #runtime;
    constructor({ folder }: { readonly folder: string }) {
        super();
        this.#runtime = Layer.effect(
            RequestDispatcher,
            RequestDispatcher.make(folder, (event) => {
                this.sendEvent(event);
            }),
        ).pipe(Layer.provideMerge([layer, Layer.succeed(Logger.LogToStderr, true)]), ManagedRuntime.make);
    }
    protected override dispatchRequest(request: DebugProtocol.Request): void {
        this.#runtime.runCallback(
            RequestDispatcher.use((dispatcher) => dispatcher.dispatch(request)),
            {
                onExit: (exit) => {
                    this.sendResponse(Exit.match(exit, { onSuccess: (body) => Object.assign(new Response(request), { body }), onFailure: (cause) => new Response(request, Cause.prettyErrors(cause).map(Struct.get('message')).join('\n')) }));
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMessage = Schema.decodeUnknownOption(Schema.Struct({ sender: Schema.String, body: Schema.String }));
const decodeOutput = Schema.decodeUnknownEffect(xmlNode({ '@engine': XmlName }, { '@engine': Option.none() }));
const decodeStop = Schema.decodeUnknownEffect(Stopped);
const decodeRename = Schema.decodeUnknownEffect(Renamed);

const accept = <S extends Schema.Constraint & { readonly DecodingServices: never }>(input: S, answer: (input: S['Type']) => Effect.Effect<unknown, Error>) => {
    const decode = Schema.decodeUnknownEffect(input);
    return (args: unknown): Effect.Effect<unknown, Error> => Effect.flatMap(decode(args), answer);
};
const invoke = <A>(subject: string, run: () => Promise<A>) => Effect.tryPromise({ try: run, catch: ObjectModelError.refused(subject) });
const query = <S extends Schema.Top>(subject: string, run: () => Promise<unknown>, schema: S) => invoke(subject, run).pipe(Effect.flatMap(Schema.decodeUnknownEffect(schema)));
const propertyExpression = (object: string, name: string) => (object === '' ? name : `${object}[${Formatter.formatJson(name)}]`);
const declaredNames = (source: string): ReadonlySet<string> => {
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
const hostLine = ({ maps, firstLine }: SessionState, file: string, line: number) => Option.match(Record.get(maps, file), { onNone: () => Option.some<number>, onSome: Struct.get('host') })(line - firstLine + 1);
const clientLine = ({ maps, firstLine }: SessionState, file: string, host: number) => Option.match(Record.get(maps, file), { onNone: () => host, onSome: (map) => map.source(host) }) - 1 + firstLine;
const buildBreakpointSet = (session: SessionState, engine: string) => ({
    '@engine': engine,
    '@flags': session.caught ? 0 : 1024,
    breakpoint: Record.collect(session.breakpoints, (file, requested) =>
        requested.flatMap(({ line, condition, hitCondition, logMessage }) => {
            const logged = logMessage?.split(/\{(?<expression>[^\{\}]*)\}/v).map((part, index) => (index % 2 === 0 ? Formatter.formatJson(part) : `(${part})`));
            const guards = [condition ?? '', logged === undefined ? '' : `$.writeln(${logged.join(' + ')}), false`].filter((guard) => guard !== '').map((guard) => `(${guard})`);
            return Option.toArray(hostLine(session, file, line)).map((target) => ({ '@file': file, '@line': target, '@enabled': true as const, ...(guards.length > 0 && { '#value': guards.join(' && ') }), ...(hitCondition !== undefined && { '@hits': hitCondition, '@count': 0 as const }) }));
        }),
    ).flat(),
});
const buildLineMap = (code: string, origin: (line: number) => Option.Option<number>) => {
    const pairs = Array.sort(Array.getSomes(Array.makeBy(code.split('\n').length, (index) => Option.map(origin(index + 1), (line) => ({ host: index + 1, line })))), Order.Struct({ line: Order.Number, host: Order.Number }));
    return { host: (line: number) => Array.findFirst(pairs, (pair) => pair.line >= line).pipe(Option.map(Struct.get('host'))), source: (host: number) => Option.getOrElse(origin(host), () => host) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScriptDebugAdapter };
