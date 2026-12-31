import { systemError } from '@rasm/errors/system-error';
import type { traceEnvironment } from '@rasm/process/trace-environment';
import type { CoreEngineInterface, EngineInterface, HookStream, ToolCallArgs } from 'claude-code';
import { Array, Channel, Effect, Formatter, Function, flow, Option, type PlatformError, Predicate, Record, Schema } from 'effect';
import { ModError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const DENIAL = /^[^:]+: \$\.[\w.]+: (?<detail>[\s\S]*)$/v;
const ERRNO = / failed(?: to start)?: (?:(?<code>E[0-9A-Z]+)|(?<refusal>DENIED|RULES_MOVED|UNHELD))(?::|$)/v;
const NAMES = ['argv', 'name', 'id', 'key', 'tool', 'command', 'path'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Host = Omit<CoreEngineInterface, 'clock' | 'env' | 'plugin' | 'session' | 'state' | 'tool' | 'ui'> & {
    readonly env: Record.ReadonlyRecord<keyof ReturnType<typeof traceEnvironment> | 'CLAUDE_CODE_DISABLE_AUTO_MEMORY' | 'CLAUDE_CODE_SAFE_MODE' | 'PATH', () => Promise<string | undefined>>;
    readonly session: Omit<CoreEngineInterface['session'], 'append' | 'surface'> & { readonly append: (row: Parameters<CoreEngineInterface['session']['append']>[0] & { readonly message: { readonly name?: never; readonly data?: never } }) => ReturnType<CoreEngineInterface['session']['append']> };
    readonly tool: Omit<CoreEngineInterface['tool'], 'call'>;
    readonly ui: Omit<CoreEngineInterface['ui'], 'render' | 'resolve'>;
};

type Answering<M, R> = { [K in keyof M]: M[K] extends (...args: never[]) => infer A ? ([A] extends [R] ? K : never) : never }[keyof M];
type Nouns<R> = { readonly [N in keyof Host as Answering<Host[N], R> extends never ? never : N]: Pick<Host[N], Answering<Host[N], R>> };
type Cancellable<R> = R | ((signal: AbortSignal) => R);
type Event = readonly [noun: string, method: string];
type Failure<E> = (cause: unknown, event: Event, first: unknown) => E;

const Refusal = Schema.Union([Schema.Struct({ deny: Schema.String }), Schema.Struct({ drop: Schema.String }), Schema.Struct({ isDelivered: Schema.Literal(false), reason: Schema.String })]);
type Answer<R, E> = R extends AsyncGenerator<infer C, infer O> ? Channel.Channel<C, E, O> : R extends Promise<infer V> ? Effect.Effect<Exclude<V, typeof Refusal.Type>, E> : Effect.Effect<R, E>;
type Lifted<A extends readonly unknown[], R, E> = (...args: A) => Answer<R, E>;
type Overloads<F, E> = F extends { (...args: infer A): infer V; (...args: infer B): infer W; (...args: infer C): infer X; (...args: infer D): infer Y; (...args: infer G): infer Z } ? Lifted<A, V, E> & Lifted<B, W, E> & Lifted<C, X, E> & Lifted<D, Y, E> & Lifted<G, Z, E> : never;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CALLS]

function lift<I>(calls: { readonly [N in keyof I]: { readonly [K in keyof I[N]]: I[N][K] extends (...args: infer A) => infer R ? (...args: A) => Cancellable<R> : never } }): <E>(run: (start: () => never, event: Event, first: unknown) => Effect.Effect<unknown, E> | Channel.Channel<unknown, E, unknown>) => {
    readonly [N in keyof I]: { readonly [K in keyof I[N]]: Overloads<I[N][K], E> };
};
function lift<R>(calls: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, (...args: never[]) => R>>): unknown {
    return <A>(run: (start: () => R, event: Event, first: unknown) => A) =>
        Record.map(calls, (methods, noun) =>
            Record.map(
                methods,
                (method, name) =>
                    (...args: never[]) =>
                        run(() => method(...args), [noun, name], args[0]),
            ),
        );
}

const begin = <R>(call: Cancellable<R>, signal: AbortSignal) => (Predicate.isFunction(call) ? call(signal) : call);
const either = (signal: AbortSignal, own: AbortSignal | undefined) => AbortSignal.any([signal, ...Array.fromNullishOr(own)]);
const nameIn = (first: unknown) => [first, ...NAMES.map((name) => (Predicate.hasProperty(first, name) ? first[name] : undefined))].flat().find(Predicate.isString);

const refusalIn = flow(
    Schema.decodeUnknownOption(Refusal),
    Option.flatMapNullishOr((refusal) => Object.values(refusal).find(Predicate.isString)),
);

// --- [FAILURES]

const modFailure: Failure<ModError> = (cause, [noun, method], first) => {
    const event = `${noun}.${method}`;
    const detail = Error.isError(cause) ? DENIAL.exec(cause.message)?.groups?.['detail'] : Option.getOrUndefined(refusalIn(cause));
    return ModError.of(detail === undefined ? { _tag: 'Failed', event } : { _tag: 'Denied', event, detail }, nameIn(first) ?? event, cause);
};

const systemFailure: Failure<PlatformError.PlatformError> = (cause, [module, method], first) => {
    const description = Error.isError(cause) && cause.message !== '' ? cause.message : Formatter.format(cause);
    const { code, refusal } = ERRNO.exec(description)?.groups ?? {};
    return systemError({ module, method, pathOrDescriptor: nameIn(first), description, code: refusal === undefined ? code : 'EACCES' })(cause);
};

// --- [RESPONSES]

const ask =
    <E>(fail: Failure<E>) =>
    <V>(start: () => Cancellable<Promise<V>>, event: Event, first: unknown) =>
        Effect.tryPromise({ try: (signal) => begin(start(), signal), catch: (cause) => fail(cause, event, first) });

const pull =
    <E>(fail: Failure<E>) =>
    (start: () => Cancellable<HookStream<object, unknown>>, event: Event, first: unknown) =>
        Channel.unwrap(
            Effect.map(Effect.abortSignal, (signal) => {
                const stream = begin(start(), signal);
                stream.result.catch(Function.constVoid);
                return Channel.fromAsyncIterable(stream, (cause) => fail(cause, event, first));
            }),
        );

const converse = <V>(start: () => Cancellable<Promise<V>>, event: Event, first: unknown) => {
    const subject = Predicate.isString(first) ? undefined : first;
    return Effect.filterOrElse(
        ask(modFailure)(start, event, subject),
        (answer): answer is Exclude<V, typeof Refusal.Type> => Option.isNone(refusalIn(answer)),
        (refusal) => modFailure(refusal, event, subject),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

function makeCalls($: EngineInterface) {
    const machine = lift<Pick<Nouns<Promise<unknown>>, 'fs' | 'process'>>({
        fs: {
            ancestors: (request) => $.fs.ancestors(request),
            copy: (from, to) => $.fs.copy(from, to),
            exists: (path) => $.fs.exists(path),
            list: (path) => $.fs.list(path),
            read: (path, options) => $.fs.read(path, options),
            remove: (path, options) => $.fs.remove(path, options),
            rename: (from, to) => $.fs.rename(from, to),
            stat: (path, options) => $.fs.stat(path, options),
            write: (path, data, options) => $.fs.write(path, data, options),
        },
        process: {
            close: (child) => $.process.close(child),
            end: (child) => $.process.end(child),
            hookEnv: () => $.process.hookEnv(),
            open: (request) => $.process.open(request),
            read: (child) => $.process.read(child),
            run: (argv, init) => $.process.run(argv, init),
            send: (input) => $.process.send(input),
            signal: (signal) => $.process.signal(signal),
        },
    })(ask(systemFailure));

    const resources = lift<Pick<Nouns<Promise<unknown>>, 'env' | 'mcp' | 'settings' | 'store'>>({
        env: { BAGGAGE: () => $.env.get('BAGGAGE'), CLAUDE_CODE_DISABLE_AUTO_MEMORY: () => $.env.get('CLAUDE_CODE_DISABLE_AUTO_MEMORY'), CLAUDE_CODE_SAFE_MODE: () => $.env.get('CLAUDE_CODE_SAFE_MODE'), PATH: () => $.env.get('PATH'), TRACEPARENT: () => $.env.get('TRACEPARENT') },
        mcp: { call: (server, tool, args, options) => $.mcp.call(server, tool, args, options), connect: (server) => $.mcp.connect(server) },
        settings: { read: (args) => $.settings.read(args) },
        store: { delete: (key, options) => $.store.delete(key, options), get: (key, options) => $.store.get(key, options), keys: () => $.store.keys(), set: (key, value, options) => $.store.set(key, value, options) },
    })(ask(modFailure));

    const requests = lift<Omit<Nouns<Promise<unknown>>, 'env' | 'fs' | 'mcp' | 'process' | 'settings' | 'store'>>({
        agent: { call: (args, options) => (signal) => $.agent.call(args, { signal: either(signal, options?.signal) }), limits: () => $.agent.limits(), list: () => $.agent.list(), register: (spec) => $.agent.register(spec), spawn: (args) => $.agent.spawn(args) },
        audio: { play: (clip, options) => (signal) => $.audio.play(clip, { ...options, signal: either(signal, options?.signal) }), speak: (text, options) => (signal) => $.audio.speak(text, { ...options, signal: either(signal, options?.signal) }) },
        command: { list: () => $.command.list(), register: (command) => $.command.register(command), run: (args) => $.command.run(args) },
        config: { list: () => $.config.list(), set: (args) => $.config.set(args) },
        http: { fetch: (url, init) => $.http.fetch(url, init) },
        model: { classify: (text, labels, options) => $.model.classify(text, labels, options), complete: (request, options) => (signal) => $.model.complete(request, { signal: either(signal, options?.signal) }), fork: (request, options) => (signal) => $.model.fork(request, { signal: either(signal, options?.signal) }) },
        prompt: { compose: (facts) => $.prompt.compose(facts), fill: (draft) => $.prompt.fill(draft), media: (args) => $.prompt.media(args), paint: (input) => $.prompt.paint(input), read: () => $.prompt.read(), submit: (prompt) => $.prompt.submit(prompt), suggest: (input) => $.prompt.suggest(input) },
        session: {
            append: (row) => $.session.append(row),
            authorize: () => $.session.authorize(),
            compact: (args) => $.session.compact(args),
            cwd: () => $.session.cwd(),
            id: () => $.session.id(),
            identity: () => $.session.identity(),
            info: () => $.session.info(),
            load: (conversation) => $.session.load(conversation),
            machine: () => $.session.machine(),
            messages: (args) => $.session.messages(args),
            model: () => $.session.model(),
            redact: (text) => $.session.redact(text),
            repo: () => $.session.repo(),
            root: () => $.session.root(),
            send: (message) => $.session.send(message),
            surfaces: () => $.session.surfaces(),
            turns: () => $.session.turns(),
            usage: (args) => $.session.usage(args),
            version: () => $.session.version(),
        },
        telemetry: { log: (entry) => $.telemetry.log(entry), mark: (entry) => $.telemetry.mark(entry) },
        theme: { clear: () => $.theme.clear(), set: (attributes) => $.theme.set(attributes) },
        tool: { check: (call) => $.tool.check(call), list: () => $.tool.list(), register: (tool) => $.tool.register(tool) },
        turn: { abort: (turn) => $.turn.abort(turn) },
        ui: {
            ask: (question, options) => $.ui.ask(question, options),
            blit: (args) => $.ui.blit(args),
            cancelNotify: (key) => $.ui.cancelNotify(key),
            close: (pane) => $.ui.close(pane),
            copy: (args) => $.ui.copy(args),
            focus: (args) => $.ui.focus(args),
            notify: (text, options) => $.ui.notify(text, options),
            open: (pane) => $.ui.open(pane),
            panes: () => $.ui.panes(),
            place: (row) => $.ui.place(row),
            scroll: (args) => $.ui.scroll(args),
            selection: () => $.ui.selection(),
            view: (view) => $.ui.view(view),
        },
        vcs: { detect: (input) => $.vcs.detect(input), diff: (input) => $.vcs.diff(input), isolate: (input) => $.vcs.isolate(input), list: (input) => $.vcs.list(input), release: (input) => $.vcs.release(input), status: (input) => $.vcs.status(input) },
        wasm: { compile: (source) => $.wasm.compile(source) },
    })(converse);

    const notifications = lift<Nouns<void>>({
        session: { waitUntil: (work, options) => $.session.waitUntil(work, options) },
        ui: { invalidate: (event, loop) => $.ui.invalidate(event, loop), log: (text, options) => $.ui.log(text, options), notice: (call, text) => $.ui.notice(call, text), status: (text) => $.ui.status(text), toast: (text, options) => $.ui.toast(text, options) },
    })((start) => Effect.sync(start));

    const { process } = lift<Pick<Nouns<AsyncGenerator>, 'process'>>({ process: { spawn: (request) => $.process.spawn(request) } })(pull(systemFailure));

    const streams = lift<Omit<Nouns<AsyncGenerator>, 'process'>>({
        http: { stream: (url, init, options) => (signal) => $.http.stream(url, init, { ...options, signal: either(signal, options?.signal) }) },
        model: { stream: (request, options) => (signal) => $.model.stream(request, { signal: either(signal, options?.signal) }) },
    })(pull(modFailure));

    return {
        ...machine,
        ...resources,
        ...requests,
        plugin: { name: $.plugin.name, root: $.plugin.root },
        http: { ...requests.http, ...streams.http },
        model: { ...requests.model, ...streams.model },
        process: { ...machine.process, ...process },
        session: { ...requests.session, ...notifications.session },
        tool: { ...requests.tool, call: <T extends string>(input: ToolCallArgs & { readonly tool: T }) => converse(() => $.tool.call<T>(input), ['tool', 'call'], input) },
        ui: { ...requests.ui, ...notifications.ui, resolve: <E extends Parameters<EngineInterface['ui']['resolve']>[0]>(e: E) => Effect.sync(() => $.ui.resolve(e)) },
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeCalls };
