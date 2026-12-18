// --- [TYPES] ---------------------------------------------------------------------------

type ConnectionHandler = { readonly handleDebugProtocolMessage: (id: number, message: { readonly sender: string; readonly body: string }) => boolean };

// --- [CONSTANTS] -----------------------------------------------------------------------

const calls = new Map<number, readonly unknown[]>();
const messages = new Map<string, { readonly name: string; readonly body: unknown }>();
const handlers = new Set<ConnectionHandler>();
const settings: { specifier?: string; engines?: readonly string[]; running?: boolean; active?: readonly object[]; frames?: readonly object[]; properties?: Readonly<Record<string, readonly object[]>>; evaluations?: Readonly<Record<string, object>> } = {};
const launch = Promise.withResolvers<void>();
const completion = Promise.withResolvers<unknown>();
const closing = Promise.withResolvers<void>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const recorded =
    <Arguments extends readonly unknown[], Answer>(name: string, answer: (...args: Arguments) => Answer) =>
    (...args: Arguments): Answer => {
        calls.set(calls.size, [name, ...args]);
        return answer(...args);
    };
const core = {
    RegisterConnectionHandler: (handler: ConnectionHandler) => {
        handlers.add(handler);
        calls.set(calls.size, ['register']);
    },
    UnregisterConnectionHandler: (handler: ConnectionHandler) => {
        handlers.delete(handler);
        calls.set(calls.size, ['unregister']);
        closing.resolve();
    },
    ResolveApplicationSpecifier: recorded('resolve', (_partial: string) => settings.specifier),
    IsApplicationRunning: recorded('running', (_specifier: string) => settings.running ?? true),
    Connect: recorded('connect', (_specifier: string, _timeout: number) => Promise.resolve({ engines: { engine: (settings.engines ?? []).map((name) => ({ '@name': name })) } })),
    SetBreakpoints: recorded('setBreakpoints', (_specifier: string, _breakpoints: unknown) => Promise.resolve()),
    GetBreakpoints: recorded('getBreakpoints', (_specifier: string, _engine: string) => Promise.resolve({ breakpoints: { breakpoint: settings.active ?? [] } })),
    GetOrSetFrame: recorded('frame', (_specifier: string, _engine: string, _frame: unknown, index: number) => Promise.resolve(settings.frames?.[index])),
    GetProperties: recorded('properties', (_specifier: string, _engine: string, request: { readonly object: string }) => Promise.resolve({ property: settings.properties?.[request.object] })),
    SendDebugCommand: recorded('command', (_specifier: string, _engine: string, _command: string, _options?: unknown) => Promise.resolve()),
    Eval: recorded('eval', (_specifier: string, _engine: string, request: { readonly file?: string; readonly source: string }) => {
        launch.resolve();
        return request.file === undefined ? Promise.resolve(settings.evaluations?.[request.source]) : completion.promise;
    }),
    DeliverDirectMessage: (listener: Readonly<Record<string, (body: unknown) => void>>, key: string) => {
        const { name, body } = messages.get(key) ?? { name: '', body: undefined };
        listener[name]?.(body);
    },
    emit: (sender: string, name: string, body: unknown) => {
        const key = String(messages.size);
        messages.set(key, { name, body });
        return [...handlers].every((handler) => handler.handleDebugProtocolMessage(1, { sender, body: key }));
    },
    configure: (stated: typeof settings) => Object.assign(settings, stated),
    snapshot: () => structuredClone([...calls.values()]),
    launched: () => launch.promise,
    finish: (result: unknown) => {
        completion.resolve(result);
    },
    closed: () => (handlers.size === 0 ? Promise.resolve() : closing.promise),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { core as 'module.exports' };
