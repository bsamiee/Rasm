// --- [TYPES] ---------------------------------------------------------------------------

type ConnectionHandler = { readonly handleDebugProtocolMessage: (id: number, message: { readonly sender: string; readonly body: string }) => boolean };
type Settings = { specifier?: string; engines?: readonly string[]; running?: boolean; active?: readonly object[]; frames?: readonly object[]; properties?: Readonly<Record<string, readonly object[]>>; evaluations?: Readonly<Record<string, object>> };

// --- [OPERATIONS] ----------------------------------------------------------------------

const opened = (settings: Settings = {}) => ({
    calls: new Map<number, readonly unknown[]>(),
    messages: new Map<string, { readonly name: string; readonly body: unknown }>(),
    handlers: new Set<ConnectionHandler>(),
    settings,
    launch: Promise.withResolvers<void>(),
    completion: Promise.withResolvers<unknown>(),
    closing: Promise.withResolvers<void>(),
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const session = opened();
const recorded =
    <Arguments extends readonly unknown[], Answer>(name: string, answer: (...args: Arguments) => Answer) =>
    (...args: Arguments): Answer => {
        session.calls.set(session.calls.size, [name, ...args]);
        return answer(...args);
    };
const core = {
    RegisterConnectionHandler: (handler: ConnectionHandler) => {
        session.handlers.add(handler);
        session.calls.set(session.calls.size, ['register']);
    },
    UnregisterConnectionHandler: (handler: ConnectionHandler) => {
        session.handlers.delete(handler);
        session.calls.set(session.calls.size, ['unregister']);
        session.closing.resolve();
    },
    ResolveApplicationSpecifier: recorded('resolve', (_partial: string) => session.settings.specifier),
    IsApplicationRunning: recorded('running', (_specifier: string) => session.settings.running ?? true),
    Connect: recorded('connect', (_specifier: string, _timeout: number) => Promise.resolve({ engines: { engine: (session.settings.engines ?? []).map((name) => ({ '@name': name })) } })),
    SetBreakpoints: recorded('setBreakpoints', (_specifier: string, _breakpoints: unknown) => Promise.resolve()),
    GetBreakpoints: recorded('getBreakpoints', (_specifier: string, _engine: string) => Promise.resolve({ breakpoints: { breakpoint: session.settings.active ?? [] } })),
    GetOrSetFrame: recorded('frame', (_specifier: string, _engine: string, _frame: unknown, index: number) => Promise.resolve(session.settings.frames?.[index])),
    GetProperties: recorded('properties', (_specifier: string, _engine: string, request: { readonly object: string }) => Promise.resolve({ property: session.settings.properties?.[request.object] })),
    SendDebugCommand: recorded('command', (_specifier: string, _engine: string, _command: string, _options?: unknown) => Promise.resolve()),
    Eval: recorded('eval', (_specifier: string, _engine: string, request: { readonly file?: string; readonly source: string }) => {
        session.launch.resolve();
        return request.file === undefined ? Promise.resolve(session.settings.evaluations?.[request.source]) : session.completion.promise;
    }),
    DeliverDirectMessage: (listener: Readonly<Record<string, (body: unknown) => void>>, key: string) => {
        const { name, body } = session.messages.get(key) ?? { name: '', body: undefined };
        listener[name]?.(body);
    },
    emit: (sender: string, name: string, body: unknown) => {
        const key = String(session.messages.size);
        session.messages.set(key, { name, body });
        return [...session.handlers].every((handler) => handler.handleDebugProtocolMessage(1, { sender, body: key }));
    },
    open: (settings: Settings) => Object.assign(session, opened(settings)),
    configure: (settings: Settings) => Object.assign(session.settings, settings),
    snapshot: () => structuredClone([...session.calls.values()]),
    launched: () => session.launch.promise,
    finish: (result: unknown) => {
        session.completion.resolve(result);
    },
    closed: () => (session.handlers.size === 0 ? Promise.resolve() : session.closing.promise),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { core as 'module.exports' };
