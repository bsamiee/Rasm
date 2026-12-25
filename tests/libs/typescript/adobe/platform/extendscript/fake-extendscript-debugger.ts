// --- [TYPES] ---------------------------------------------------------------------------

type ConnectionHandler = { readonly handleDebugProtocolMessage: (id: number, message: { readonly sender: string; readonly body: string }) => boolean };
type Settings = { specifier?: string; engines?: readonly string[]; running?: boolean; active?: readonly object[]; frames?: readonly object[]; stop?: object; properties?: Readonly<Record<string, readonly object[]>>; evaluations?: Readonly<Record<string, object>> };

// --- [OPERATIONS] ----------------------------------------------------------------------

const settings: Settings = {};
const session = { settings, calls: new Map<number, readonly unknown[]>(), messages: new Map<string, { readonly name: string; readonly body: unknown }>(), handlers: new Set<ConnectionHandler>(), launch: Promise.withResolvers<void>(), completion: Promise.withResolvers<unknown>(), closing: Promise.withResolvers<void>() };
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
    GetBreak: recorded('getBreak', (_specifier: string, _engine: string) => (session.settings.stop === undefined ? Promise.reject(new Error('Engine is running')) : Promise.resolve(session.settings.stop))),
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
    configure: (stated: Settings) => Object.assign(settings, stated),
    snapshot: () => structuredClone([...session.calls.values()]),
    launched: () => session.launch.promise,
    finish: (result: unknown) => {
        session.completion.resolve(result);
    },
    closed: () => (session.handlers.size === 0 ? Promise.resolve() : session.closing.promise),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { core as 'module.exports' };
