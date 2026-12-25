import { createRequire } from 'node:module';
import { layer } from '@effect/platform-node/NodeServices';
import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { DebugSession, Event, ExitedEvent, Handles, InitializedEvent, InvalidatedEvent, OutputEvent, Response, Scope, Source, StackFrame, TerminatedEvent, Thread } from '@vscode/debugadapter';
import type { DebugProtocol } from '@vscode/debugprotocol';
import type { Pattern } from 'acorn';
import { parse } from 'acorn-loose';
import { base, simple } from 'acorn-walk';
import { Array, Cause, Context, Deferred, Effect, Exit, FileSystem, Formatter, Function, Layer, Logger, ManagedRuntime, Number, Option, Order, Path, Predicate, Queue, Record, Ref, Schema, Semaphore, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { lower } from '#/lower';

// --- [VALUES] --------------------------------------------------------------------------

const CAUGHT = { filter: 'caught', label: 'Caught exceptions', default: false } satisfies DebugProtocol.ExceptionBreakpointsFilter;
const DECLARED: ReadonlySet<string> = new Set(['BlockStatement', 'EmptyStatement', 'FunctionDeclaration']);
const LEAF_TYPES: ReadonlySet<string> = new Set(['undefined', 'null', 'boolean', 'number', 'string', 'error', 'Function']);
const NOT_XML = /[^\t\n\r -\u{D7FF}\u{E000}-\u{FFFD}\u{10000}-\u{10FFFF}]/gv;
const THREAD = 1;

// --- [TYPES] ---------------------------------------------------------------------------

interface Session {
    readonly host: Option.Option<{ readonly specifier: string; readonly engine: string; readonly program: Option.Option<string> }>;
    readonly client: { readonly firstLine: 0 | 1; readonly refreshes: boolean };
    readonly breakpoints: Record.ReadonlyRecord<string, readonly (typeof SourceBreakpoint.Type & { readonly id: number })[]>;
    readonly issued: number;
    readonly caught: boolean;
    readonly lines: Record.ReadonlyRecord<string, readonly { readonly host: number; readonly source: number; readonly stops: boolean }[]>;
    readonly reason: 'entry' | 'breakpoint' | 'step' | 'pause';
    readonly stop: Option.Option<Xml.Element>;
    readonly frame: number;
}
interface Handler {
    readonly handleDebugProtocolMessage: (reason: number, message: { readonly sender: string; readonly body: string }) => boolean;
}
type Attributes = Readonly<Record<string, string | number | boolean>>;

const fn = <F extends (...args: never[]) => unknown>() => Schema.declare<F>((value): value is F => Predicate.isFunction(value));
const Core = Schema.Struct({
    RegisterConnectionHandler: fn<(handler: Handler) => void>(),
    UnregisterConnectionHandler: fn<(handler: Handler) => void>(),
    ResolveApplicationSpecifier: fn<(partial: string) => string>(),
    GetInstalledApplications: fn<() => readonly { readonly specifier: string }[]>(),
    IsApplicationRunning: fn<(specifier: string) => boolean>(),
    CheckSyntax: fn<(source: string, path: string) => unknown>(),
    ConvertPathToUri: fn<(path: string) => string>(),
    ConvertUriToPath: fn<(uri: string) => string>(),
    sendDebugRequest: fn<(specifier: string, body: string, timeout?: number) => Promise<{ readonly message: { readonly body: string } }>>(),
});
const Target = Schema.Struct({ specifier: Schema.String, engine: Schema.OptionFromOptionalKey(Schema.String) });
const SourceBreakpoint = Schema.Struct({ line: Schema.Int, condition: Schema.optionalKey(Schema.String), hitCondition: Schema.optionalKey(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0))), logMessage: Schema.optionalKey(Schema.String) });
const DefaultFalse = Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)));
const Arguments = {
    initialize: Schema.Struct({ linesStartAt1: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))), supportsInvalidatedEvent: DefaultFalse }),
    launch: Schema.Struct({ ...Target.fields, program: Schema.String, stopOnEntry: DefaultFalse }),
    setBreakpoints: Schema.Struct({ source: Schema.Struct({ path: Schema.String }), breakpoints: Schema.Array(SourceBreakpoint).pipe(Schema.withDecodingDefaultKey(Effect.sync(Array.empty))) }),
    breakpointLocations: Schema.Struct({ source: Schema.Struct({ path: Schema.String }), line: Schema.Int, endLine: Schema.optionalKey(Schema.Int) }),
    setExceptionBreakpoints: Schema.Struct({ filters: Schema.Array(Schema.String) }),
    stackTrace: Schema.Struct(Struct.Record(['startFrame', 'levels'], Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))))),
    source: Schema.Struct({ sourceReference: Schema.Int }),
    scopes: Schema.Struct({ frameId: Schema.Int }),
    variables: Schema.Struct({ variablesReference: Schema.Int }),
    setVariable: Schema.Struct({ variablesReference: Schema.Int, name: Schema.String, value: Schema.String }),
    setExpression: Schema.Struct({ expression: Schema.String, value: Schema.String, frameId: Schema.OptionFromOptionalKey(Schema.Int) }),
    completions: Schema.Struct({ text: Schema.String, column: Schema.Int, frameId: Schema.OptionFromOptionalKey(Schema.Int) }),
    evaluate: Schema.Struct({ expression: Schema.String, frameId: Schema.OptionFromOptionalKey(Schema.Int) }),
    disconnect: Schema.Struct({ terminateDebuggee: DefaultFalse }),
};

class RequestDispatcher extends Context.Service<RequestDispatcher>()('@rasm/extendscript/debug-adapter/RequestDispatcher', {
    make: Effect.fnUntraced(function* (folder: string, emit: (...events: readonly DebugProtocol.Event[]) => Effect.Effect<void>) {
        const [files, path, scope, reports, state, configured, stopLock] = yield* Effect.all([
            FileSystem.FileSystem,
            Path.Path,
            Effect.scope,
            Queue.unbounded<Effect.Effect<unknown, Error>>(),
            Ref.make<Session>({ host: Option.none(), client: { firstLine: 1, refreshes: false }, breakpoints: Record.empty(), issued: 1, caught: false, lines: Record.empty(), reason: 'breakpoint', stop: Option.none(), frame: 0 }),
            Deferred.make<void>(),
            Semaphore.make(1),
        ]);
        const variables = new Handles<{ readonly frame: Option.Option<number>; readonly object: string; readonly names: Option.Option<ReadonlySet<string>> }>();
        const sources = new Handles<string>();
        const coreFile = path.join(folder, 'extension', 'dist', 'core', 'ESDCore.js');
        const coreRefused = ObjectModelError.refused(`Adobe ExtendScript debugger core ${coreFile}`);
        const core = yield* Effect.try({ try: (): unknown => createRequire(import.meta.url)(coreFile), catch: coreRefused }).pipe(Effect.flatMap((module) => Effect.mapError(Schema.decodeUnknownEffect(Core)(module), coreRefused)));

        // --- [HOST]

        const session = Ref.get(state);
        const patch = (fields: Partial<Session>) => Ref.updateAndGet(state, (current) => ({ ...current, ...fields }));
        const host = session.pipe(Effect.map(Struct.get('host')), Effect.flatMap(Effect.fromOption(ObjectModelError.unavailable('ExtendScript engine for session'))));
        const request = (specifier: string, name: string, attributes?: Attributes, content?: string, timeout?: number) => {
            const refused = ObjectModelError.refused(`${name} in ${specifier}`);
            return Effect.tryPromise({ try: () => core.sendDebugRequest(specifier, writeElement(name, attributes, content), timeout), catch: refused }).pipe(Effect.flatMap(({ message: { body } }) => (body === '' ? Effect.succeedNone : Effect.mapError(Effect.asSome(readElement(body)), refused))));
        };
        const tell = (name: string, attributes?: Attributes, content?: string) => Effect.flatMap(host, ({ specifier, engine }) => request(specifier, name, { engine, ...attributes }, content));
        const ask = (name: string, attributes?: Attributes, content?: string) => Effect.flatMap(tell(name, attributes, content), Effect.fromOption(ObjectModelError.refused(`empty reply to ${name}`)));
        const uriOf = (file: string) => (path.isAbsolute(file) ? core.ConvertPathToUri(file) : file);
        const fileOf = Effect.fnUntraced(function* ({ attributes: { file = '' } }: Xml.Element) {
            const held = yield* Effect.try({ try: () => core.ConvertUriToPath(file), catch: ObjectModelError.refused(`path of ${file}`) });
            return (yield* files.exists(held)) ? { file: held, onDisk: true } : { file, onDisk: false };
        });
        const writeBreakpoints = (current: Session) =>
            Record.collect(current.breakpoints, (file, entries) =>
                entries.flatMap(({ line, condition, hitCondition, logMessage }) => {
                    const logged = logMessage?.split(/\{(?<expression>[^\{\}]*)\}/v).map((part, index) => (index % 2 === 0 ? Formatter.formatJson(part) : `(${part})`));
                    const guards = [condition ?? '', logged === undefined ? '' : `$.writeln(${logged.join(' + ')}), false`].filter((guard) => guard !== '').map((guard) => `(${guard})`);
                    return Option.toArray(hostLine(current, file, line)).map((at) => writeElement('breakpoint', { file: uriOf(file), line: at, enabled: true, ...(hitCondition !== undefined && { hits: hitCondition }) }, guards.length === 0 ? '' : writeText(guards.join(' && '))));
                }),
            )
                .flat()
                .join('');
        const tableOf = Effect.fnUntraced(function* (file: string) {
            const { host: held, lines } = yield* session;
            return Option.exists(held, ({ program }) => Option.contains(program, file)) ? Record.get(lines, file) : yield* Effect.option(Effect.map(files.readFileString(file), (code) => tabulate(code, Option.some)));
        });
        const place = (current: Session) => tell('breakpoints', { flags: flagsOf(current) }, writeBreakpoints(current));

        // --- [STOP]

        const release = Effect.sync(() => {
            variables.reset();
            sources.reset();
        });
        const end = Effect.andThen(release, patch({ host: Option.none(), stop: Option.none() }));
        const frameAt = (frame: number) => Effect.flatMap(session, ({ stop }) => Option.match(frame === 0 ? Option.flatMap(stop, Xml.child('frame')) : Option.none(), { onNone: () => ask('get-frame', { frame }), onSome: Effect.succeed }));
        const select = (frame: Option.Option<number>) =>
            Effect.flatMap(session, ({ frame: selected }) =>
                Option.match(
                    Option.filter(frame, (index) => index !== selected),
                    { onNone: () => Effect.void, onSome: (index) => Effect.asVoid(Effect.andThen(tell('set-frame', { frame: index }), patch({ frame: index }))) },
                ),
            );
        const describe = ({ frame, object, value, type }: { readonly frame: Option.Option<number>; readonly object: string; readonly value: string; readonly type: string }) => ({ value, type, variablesReference: LEAF_TYPES.has(type) ? 0 : variables.create({ frame, object, names: Option.none() }) });
        const variableAt = (reference: number) => Effect.fromNullishOr(variables.get(reference)).pipe(Effect.mapError(ObjectModelError.unavailable(`variables reference ${reference} at stop`)));
        const evaluate = Effect.fnUntraced(function* (frame: Option.Option<number>, expression: string, object: string) {
            const { stop } = yield* session;
            yield* Option.isSome(Option.flatMap(stop, Xml.child('error'))) ? ObjectModelError.unavailable('evaluation at an ExtendScript exception stop, read scopes or exception to preserve the pending throw')() : select(frame);
            const reply = yield* ask('eval', { debug: 0 }, writeElement('source', {}, writeText(expression)));
            return yield* Option.match(Xml.child(reply, 'error'), {
                onNone: () => Effect.map(Effect.fromOption(Xml.child(reply, 'value'), ObjectModelError.refused(`evaluation of ${expression}`)), (value) => describe({ frame, object, ...valueOf(value) })),
                onSome: (error) => ObjectModelError.thrown(`${expression}: ${Xml.text(error)}`, lineOf(error))(),
            });
        });

        const assign = Effect.fnUntraced(function* (frame: Option.Option<number>, target: string, value: string, object: string) {
            const { client } = yield* session;
            const assigned = yield* evaluate(frame, `${target} = (${value})`, object);
            yield* client.refreshes ? emit(new InvalidatedEvent(['variables'])) : Effect.void;
            return assigned;
        });

        // --- [REPORTS]

        const report = Effect.fnUntraced(function* (stop: Xml.Element) {
            const current = yield* patch({ stop: Option.some(stop), frame: 0 });
            const error = Xml.child(stop, 'error');
            const reason = Option.isSome(error) ? 'exception' : current.reason;
            const top = Option.getOrElse(Xml.child(stop, 'frame'), () => stop);
            const { file } = yield* fileOf(top);
            const hits = reason === 'breakpoint' ? (current.breakpoints[file] ?? []).filter(({ line }) => Option.exists(lineOf(top), (at) => Option.contains(hostLine(current, file, line), at))) : [];
            yield* emit(new Event('stopped', { reason, threadId: THREAD, ...Record.getSomes({ text: Option.map(error, Xml.text) }), ...(hits.length > 0 && { hitBreakpointIds: hits.map(Struct.get('id')) }) } satisfies DebugProtocol.StoppedEvent['body']));
        }, stopLock.withPermits(1));
        const rename = Effect.fnUntraced(function* ({ attributes: { old, new: engine = '' } }: Xml.Element) {
            const held = yield* host;
            const renamed = engine === '' ? Effect.andThen(end, Option.isSome(held.program) ? Effect.void : emit(new TerminatedEvent())) : patch({ host: Option.some({ ...held, engine }) });
            yield* held.engine === old ? renamed : Effect.void;
        });
        const conclude = Effect.fnUntraced(function* (program: string, reply: Option.Option<Xml.Element>) {
            const current = yield* end;
            const error = Option.flatMap(reply, Xml.child('error'));
            const value = Option.flatMap(reply, Xml.child('value')).pipe(
                Option.map(valueOf),
                Option.filter(({ type }) => type !== 'undefined'),
            );
            const failed = yield* Effect.forEach(
                Option.toArray(error),
                Effect.fnUntraced(function* (thrown) {
                    const { file, onDisk } = yield* fileOf(thrown);
                    const at = onDisk ? file : program;
                    return new OutputEvent(`${[at, ...Option.toArray(lineOf(thrown)).map((line) => clientLine(current, at, line)), Xml.text(thrown)].join(':')}\n`, 'stderr');
                }),
            );
            yield* emit(...failed, ...Option.toArray(value).map((result) => new OutputEvent(`${result.value}\n`, 'stdout')), new ExitedEvent(failed.length), new TerminatedEvent());
        });
        const notices: Record.ReadonlyRecord<string, (notice: Xml.Element) => Effect.Effect<unknown, Error>> = { break: report, print: (printed) => emit(new OutputEvent(Xml.text(printed), 'console')), 'engine-name': rename };
        const receive = Effect.fnUntraced(function* (sender: string, body: string) {
            const { host: held } = yield* session;
            const own = Option.filter(held, ({ specifier }) => specifier === sender.split('#', 1)[0]);
            yield* Effect.forEach(
                Option.toArray(own),
                Effect.fnUntraced(function* ({ engine }) {
                    const notice = yield* readElement(body);
                    yield* (notice.attributes['engine'] ?? engine) === engine ? (notices[notice.name]?.(notice) ?? Effect.void) : Effect.void;
                }),
            );
        });
        const handler: Handler = { handleDebugProtocolMessage: (_, { sender, body }) => Queue.offerUnsafe(reports, receive(sender, body)) };
        yield* Effect.acquireRelease(Effect.try({ try: () => core.RegisterConnectionHandler(handler), catch: coreRefused }), () => Effect.try({ try: () => core.UnregisterConnectionHandler(handler), catch: coreRefused }).pipe(Effect.ignore({ log: true })));
        yield* Stream.fromQueue(reports).pipe(
            Stream.runForEach((each) => Effect.catchCause(each, Effect.logError)),
            Effect.forkScoped,
        );

        // --- [REQUESTS]

        const connect = Effect.fnUntraced(function* ({ specifier: requested, engine }: typeof Target.Type, program: Option.Option<string>) {
            const specifier = yield* Effect.try({ try: () => core.ResolveApplicationSpecifier(requested), catch: (cause) => SearchError.from({ _tag: 'Missing' }, 'application', { query: requested, candidates: core.GetInstalledApplications().map(Struct.get('specifier')) })(cause) });
            yield* Effect.try({ try: () => core.IsApplicationRunning(specifier), catch: ObjectModelError.refused(`running status of ${specifier}`) }).pipe(Effect.filterOrFail(Function.identity, ObjectModelError.unavailable(`running instance of ${specifier}`)));
            const engines = Option.toArray(yield* request(specifier, 'connect', {}, '', 60)).flatMap(Xml.children('engine'));
            const name = yield* lookup(
                engines.map(({ attributes }) => attributes['name'] ?? ''),
                { subject: `engine of ${specifier}`, name: Option.getOrUndefined(engine), names: Array.of },
            );
            yield* patch({ host: Option.some({ specifier, engine: name, program }) });
            yield* emit(new InitializedEvent());
            yield* Deferred.await(configured);
        });
        const atStop: Record.ReadonlyRecord<string, (args: unknown) => Effect.Effect<unknown, Error>> = {
            stackTrace: accept(
                Arguments.stackTrace,
                Effect.fnUntraced(function* ({ startFrame, levels }) {
                    const current = yield* session;
                    const totalFrames = framesOf(current.stop);
                    const stackFrames = yield* Effect.forEach(
                        Array.makeBy(totalFrames, Function.identity).slice(startFrame, levels === 0 ? undefined : startFrame + levels),
                        Effect.fnUntraced(function* (index) {
                            const frame = yield* frameAt(index);
                            const { file, onDisk } = yield* fileOf(frame);
                            const { name, type } = frame.attributes;
                            const line = Option.getOrUndefined(Option.map(lineOf(frame), (at) => clientLine(current, file, at)));
                            return type === 'script' ? new StackFrame(index, name ?? '[anonymous]', onDisk ? new Source(path.basename(file), file) : new Source(file || `frame-${index}.jsx`, undefined, sources.create(sourceOf(frame))), line) : new StackFrame(index, name ?? `[${type}]`);
                        }),
                        { concurrency: 'unbounded' },
                    );
                    return { stackFrames, totalFrames };
                }),
            ),
            scopes: accept(
                Arguments.scopes,
                Effect.fnUntraced(function* ({ frameId }) {
                    const top = yield* frameAt(frameId);
                    const frame = Option.some(frameId);
                    const [label, names] = Record.has(top.attributes, 'name') ? (['Local', Option.none()] as const) : (['Script', Option.some(declaredNames(sourceOf(top)))] as const);
                    return { scopes: [new Scope(label, variables.create({ frame, object: '', names })), new Scope('Global', variables.create({ frame, object: '$.global', names: Option.none() }), true)] };
                }),
            ),
            variables: accept(
                Arguments.variables,
                Effect.fnUntraced(function* ({ variablesReference }) {
                    const { frame, object, names } = yield* variableAt(variablesReference);
                    yield* select(frame);
                    const listed = yield* ask('get-properties', { object, all: true, max: 2 ** 31 - 1 });
                    const receiver = object === '' && Option.contains(frame, 0) ? Xml.children(listed, 'value') : [];
                    return {
                        variables: [...receiver, ...Xml.children(listed, 'property')].flatMap((property) => {
                            const { name = '', readonly } = property.attributes;
                            const evaluateName = memberOf(object, name);
                            return Option.exists(names, (declared) => !declared.has(name)) ? [] : [{ name, evaluateName, ...describe({ frame, object: evaluateName, ...valueOf(property) }), ...(readonly === 'true' && { presentationHint: { attributes: ['readOnly'] } }) }];
                        }),
                    } satisfies DebugProtocol.VariablesResponse['body'];
                }),
            ),
            setVariable: accept(
                Arguments.setVariable,
                Effect.fnUntraced(function* ({ variablesReference, name, value }) {
                    const { frame, object } = yield* variableAt(variablesReference);
                    const member = memberOf(object, name);
                    return yield* assign(frame, member, value, member);
                }),
            ),
            setExpression: accept(Arguments.setExpression, ({ expression, value, frameId }) => assign(frameId, expression, value, `(${expression})`)),
            completions: accept(
                Arguments.completions,
                Effect.fnUntraced(function* ({ text, column, frameId }) {
                    const typed = text.slice(0, column - 1);
                    const { object, prefix = '' } = /(?:(?<![\w"$'.\[\]])(?<object>[\w"$'.\[\]]+)\.)?(?<![\w$])(?<prefix>[\w$]*)$/v.exec(typed)?.groups ?? {};
                    yield* select(frameId);
                    const listed = yield* Effect.forEach(object === undefined ? ['', '$.global'] : [object], (each) => ask('get-properties', { object: each, all: true, max: -1 }));
                    const names = Array.dedupe(listed.flatMap(Xml.children('property')).flatMap(({ attributes: { name = '' } }) => (name.startsWith(prefix) && /^[\w$]+$/v.test(name) ? [name] : [])));
                    return { targets: names.map((label) => ({ label, start: typed.length - prefix.length, length: prefix.length })) } satisfies DebugProtocol.CompletionsResponse['body'];
                }),
            ),
            evaluate: accept(Arguments.evaluate, ({ expression, frameId }) => Effect.map(evaluate(frameId, expression, `(${expression})`), ({ value, type, variablesReference }) => ({ result: value, type, variablesReference }))),
            ...Record.map({ continue: ['continue', 'breakpoint'], next: ['stepover', 'step'], stepIn: ['stepinto', 'step'], stepOut: ['stepout', 'step'], pause: ['break', 'pause'] } as const, ([command, reason]) =>
                Effect.fnUntraced(function* () {
                    yield* tell(command, { flags: flagsOf(yield* session) });
                    yield* Effect.andThen(release, patch({ reason, stop: Option.none(), frame: 0 }));
                }),
            ),
        };
        const requests: Record.ReadonlyRecord<string, (args: unknown) => Effect.Effect<unknown, Error>> = {
            ...Record.map(atStop, (answer) => (args: unknown) => stopLock.withPermits(1)(answer(args))),
            initialize: accept(Arguments.initialize, ({ linesStartAt1, supportsInvalidatedEvent }) =>
                Effect.as(patch({ client: { firstLine: linesStartAt1 ? 1 : 0, refreshes: supportsInvalidatedEvent } }), {
                    supportsConfigurationDoneRequest: true,
                    supportsConditionalBreakpoints: true,
                    supportsHitConditionalBreakpoints: true,
                    supportsLogPoints: true,
                    supportsBreakpointLocationsRequest: true,
                    supportsCompletionsRequest: true,
                    supportsSetVariable: true,
                    supportsSetExpression: true,
                    supportsEvaluateForHovers: true,
                    supportsClipboardContext: true,
                    supportsExceptionInfoRequest: true,
                    supportTerminateDebuggee: true,
                    exceptionBreakpointFilters: [CAUGHT],
                } satisfies DebugProtocol.Capabilities),
            ),
            configurationDone: () => Effect.asVoid(Deferred.succeed(configured, undefined)),
            attach: accept(
                Target,
                Effect.fnUntraced(function* (target) {
                    yield* connect(target, Option.none());
                    const held = yield* Effect.option(ask('get-break'));
                    yield* Queue.offerAll(reports, Option.toArray(Option.filter(held, (stop) => framesOf(Option.some(stop)) > 0)).map(report));
                }),
            ),
            launch: accept(
                Arguments.launch,
                Effect.fnUntraced(function* ({ program, stopOnEntry, ...target }) {
                    const written = yield* files.readFileString(program);
                    const { code, origin } = path.extname(program).toLowerCase().startsWith('.jsx') ? { code: written, origin: Option.some<number> } : yield* lower(written, { filename: program });
                    const { lines } = yield* patch({ lines: { [program]: tabulate(code, origin) }, reason: stopOnEntry ? 'entry' : 'breakpoint' });
                    yield* Option.match(decodeSyntaxError(core.CheckSyntax(code, program)), { onNone: () => Effect.void, onSome: ({ errorText, line }) => ObjectModelError.thrown(`${program}: ${errorText}`, Option.some(sourceLine(lines[program], line)))() });
                    yield* connect(target, Option.some(program));
                    const current = yield* session;
                    const flags = flagsOf(current);
                    yield* tell('eval', { file: uriOf(program), debug: stopOnEntry ? 2 : 1, flags }, `${writeElement('source', {}, writeText(code))}${writeElement('breakpoints', { flags }, writeBreakpoints(current))}`).pipe(
                        Effect.catch(({ message }) => Effect.succeedSome<Xml.Element>({ name: 'evalresult', attributes: {}, children: [{ name: 'error', attributes: {}, children: [message] }] })),
                        Effect.flatMap((reply) => Queue.offer(reports, conclude(program, reply))),
                        Effect.forkIn(scope),
                    );
                }),
            ),
            setBreakpoints: accept(
                Arguments.setBreakpoints,
                Effect.fnUntraced(function* ({ source: { path: file }, breakpoints }) {
                    const table = yield* tableOf(file);
                    const current = yield* Ref.updateAndGet(state, (before) => ({
                        ...before,
                        lines: { ...before.lines, ...Record.getSomes({ [file]: table }) },
                        issued: before.issued + breakpoints.length,
                        breakpoints: Record.set(
                            before.breakpoints,
                            file,
                            Array.map(breakpoints, (breakpoint, index) => ({ ...breakpoint, id: before.issued + index })),
                        ),
                    }));
                    yield* place(current);
                    const held = yield* Effect.filter(Xml.children(yield* ask('get-breakpoints'), 'breakpoint'), (breakpoint) => Effect.map(fileOf(breakpoint), (at) => at.file === file));
                    const active = new Set(held.flatMap((breakpoint) => Option.toArray(lineOf(breakpoint))));
                    return {
                        breakpoints: (current.breakpoints[file] ?? []).map(({ id, line }) =>
                            Option.match(hostLine(current, file, line), {
                                onNone: () => ({ id, verified: false, line, message: 'No statement starts at or after this line' }),
                                onSome: (at) => ({ id, verified: active.has(at), line: clientLine(current, file, at), ...(!active.has(at) && { message: 'The engine holds no breakpoint at this line' }) }),
                            }),
                        ),
                    } satisfies DebugProtocol.SetBreakpointsResponse['body'];
                }),
            ),
            breakpointLocations: accept(
                Arguments.breakpointLocations,
                Effect.fnUntraced(function* ({ source: { path: file }, line, endLine = line }) {
                    const [{ client }, table] = yield* Effect.all([session, tableOf(file)]);
                    const starts = Array.flatten(Option.toArray(table)).flatMap(({ source, stops }) => (stops ? [source - 1 + client.firstLine] : []));
                    return { breakpoints: Array.dedupe(starts.filter(Number.between({ minimum: line, maximum: endLine }))).map((at) => ({ line: at })) } satisfies DebugProtocol.BreakpointLocationsResponse['body'];
                }),
            ),
            setExceptionBreakpoints: accept(Arguments.setExceptionBreakpoints, ({ filters }) => Effect.flatMap(patch({ caught: filters.includes(CAUGHT.filter) }), place)),
            threads: () => Effect.map(host, ({ engine }) => ({ threads: [new Thread(THREAD, engine)] })),
            exceptionInfo: () =>
                session.pipe(
                    Effect.flatMap(({ stop }) => Effect.fromOption(Option.flatMap(stop, Xml.child('error')), ObjectModelError.unavailable('exception at stop'))),
                    Effect.map((error) => ({ exceptionId: error.attributes['id'] ?? '', description: Xml.text(error), breakMode: 'always' }) satisfies DebugProtocol.ExceptionInfoResponse['body']),
                ),
            source: accept(Arguments.source, ({ sourceReference }) => Effect.succeed({ content: sources.get(sourceReference, '') })),
            disconnect: accept(
                Arguments.disconnect,
                Effect.fnUntraced(function* ({ terminateDebuggee }) {
                    const current = yield* patch({ breakpoints: Record.empty(), caught: false });
                    const ending = tell(terminateDebuggee ? 'halt' : 'continue', { flags: flagsOf(current), shutdown: true });
                    yield* Option.isSome(current.host) ? Effect.andThen(place(current), terminateDebuggee || Option.isSome(current.stop) ? ending : Effect.void) : Effect.void;
                }),
            ),
        };
        return {
            dispatch: Effect.fnUntraced(function* ({ command, arguments: args = {} }: DebugProtocol.Request) {
                const [, answer] = yield* lookup(Record.toEntries(requests), { subject: 'debug request', name: command, names: ([name]) => [name] });
                return yield* answer(args);
            }),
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
    constructor({ extensionFolder }: { readonly extensionFolder: string }) {
        super();
        const emit = (...events: readonly DebugProtocol.Event[]) =>
            Effect.sync(() => {
                events.forEach((event) => {
                    this.sendEvent(event);
                });
            });
        this.#runtime = Layer.effect(RequestDispatcher, RequestDispatcher.make(extensionFolder, emit)).pipe(Layer.provideMerge([layer, Layer.succeed(Logger.LogToStderr, true)]), ManagedRuntime.make);
    }
    protected override dispatchRequest(request: DebugProtocol.Request): void {
        this.#runtime.runCallback(
            RequestDispatcher.use(({ dispatch }) => dispatch(request)),
            {
                onExit: (exit) => {
                    this.sendResponse(Exit.match(exit, { onSuccess: (body) => Object.assign(new Response(request), { body }), onFailure: (cause) => new Response(request, Cause.prettyErrors(cause).map(explain).join('\n')) }));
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

const accept = <S extends Schema.Constraint & { readonly DecodingServices: never }>(input: S, answer: (input: S['Type']) => Effect.Effect<unknown, Error>) => {
    const decode = Schema.decodeUnknownEffect(input);
    return (args: unknown): Effect.Effect<unknown, Error> => Effect.flatMap(decode(args), answer);
};
const explain = (error: unknown) => Array.unfold(error, (current) => Option.map(Option.liftPredicate(current, Predicate.isError), ({ message, cause }) => [message, cause] as const)).join(': ');

// --- [XML]

const writeElement = (name: string, attributes: Attributes = {}, content = '') => `<${name}${Record.collect(attributes, (key, value) => ` ${key}="${`${value}`.replaceAll(/[\t\n\r"&<]/gv, (character) => `&#${character.charCodeAt(0)};`)}"`).join('')}${content === '' ? '/>' : `>${content}</${name}>`}`;
const writeText = (text: string) => `<![CDATA[${text.replaceAll(']]>', ']]]]><![CDATA[>')}]]>`;
const readElement = (body: string) => Effect.fromResult(Xml.parse(body.replaceAll(NOT_XML, (character) => (character < ' ' ? String.fromCodePoint(0x24_00 + character.charCodeAt(0)) : '\u{FFFD}'))));
const decodeSyntaxError = Schema.decodeUnknownOption(Schema.Struct({ errorText: Schema.Union([Schema.String, Schema.Finite]), line: Schema.Finite }));
const decodeLine = Schema.decodeUnknownOption(Schema.FiniteFromString.check(Schema.isInt()));
const lineOf = ({ attributes }: Xml.Element) => decodeLine(attributes['line']);
const valueOf = (element: Xml.Element) => ({ value: Xml.text(element), type: element.attributes['type'] ?? '' });
const sourceOf = (frame: Xml.Element) => Option.match(Xml.child(frame, 'source'), { onNone: () => '', onSome: Xml.text });
const framesOf = (stop: Session['stop']) => Option.match(Option.flatMap(stop, Xml.child('stack')), { onNone: () => 0, onSome: (stack) => Xml.children(stack, 'frameinfo').length });

// --- [SOURCE]

const flagsOf = ({ caught }: Session) => (caught ? 0 : 1024);
const hostLine = ({ lines, client }: Session, file: string, line: number) => {
    const wanted = line - client.firstLine + 1;
    return Option.match(Record.get(lines, file), {
        onNone: () => Option.some(wanted),
        onSome: (table) =>
            Option.map(
                Array.findFirst(table, ({ source, stops }) => stops && source >= wanted),
                Struct.get('host'),
            ),
    });
};
const sourceLine = (table: Session['lines'][string] | undefined, at: number) => table?.find(({ host }) => host === at)?.source ?? at;
const clientLine = ({ lines, client }: Session, file: string, at: number) => sourceLine(lines[file], at) - 1 + client.firstLine;
const memberOf = (object: string, name: string) => (object === '' ? name : `${object}[${Formatter.formatJson(name)}]`);
const tabulate = (code: string, origin: (line: number) => Option.Option<number>) => {
    const starts = new Set<number>();
    simple(parse(code, { ecmaVersion: 'latest', locations: true }), {
        Statement: ({ type, loc }) => {
            if (Predicate.isNotNullish(loc) && !DECLARED.has(type)) {
                starts.add(loc.start.line);
            }
        },
    });
    return Array.sortWith(Array.getSomes(Array.makeBy(code.split('\n').length, (index) => Option.map(origin(index + 1), (source) => ({ host: index + 1, source, stops: starts.has(index + 1) })))), Struct.get('source'), Order.Number);
};
const declaredNames = (source: string): ReadonlySet<string> => {
    const names = new Set<string>();
    const declare = (node: Pattern | null) => {
        if (node?.type === 'Identifier') {
            names.add(node.name);
        }
    };
    simple(
        parse(source, { ecmaVersion: 'latest' }),
        {
            Pattern: declare,
            FunctionDeclaration: ({ id }) => {
                declare(id);
            },
        },
        { ...base, Function: Function.constVoid },
    );
    return names;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScriptDebugAdapter };
