import { getEventListeners } from 'node:events';
import { createContext, runInContext } from 'node:vm';
import { Array, Cause, Effect, Number, Option, Record, Ref, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ES6_GLOBALS = ['Promise', 'Proxy', 'Reflect', 'Symbol', 'Map', 'Set', 'WeakMap', 'WeakSet', 'BigInt', 'Atomics', 'SharedArrayBuffer'] as const;
const DIALOG_NAMES = ['alert', 'confirm', 'prompt'] as const;

// --- [SERVICES] ------------------------------------------------------------------------

class HostEmitter extends EventTarget {
    readonly #accepts: (event: string) => boolean;
    readonly #events = new Set<string>();
    readonly #onAdd: ((type: string) => void) | undefined;

    constructor({
        accepts = true,
        onAdd,
    }: {
        readonly accepts?: boolean | ((event: string) => boolean);
        readonly onAdd?: (type: string) => void;
    } = {}) {
        super();
        this.#accepts = typeof accepts === 'function' ? accepts : () => accepts;
        this.#onAdd = onAdd;
    }

    subscribeToEvent(name: string) {
        return this.#accepts(name);
    }

    override addEventListener(type: string, callback: EventListenerOrEventListenerObject | null, options?: AddEventListenerOptions | boolean) {
        const before = getEventListeners(this, type).length;
        super.addEventListener(type, callback, options);
        if (getEventListeners(this, type).length > before) {
            this.#events.add(type);
            this.#onAdd?.(type);
        }
    }

    listenerCount(type?: string) {
        return type === undefined ? Number.sumAll(this.#events.values().map((event) => getEventListeners(this, event).length)) : getEventListeners(this, type).length;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stubGlobals = (entries: Record.ReadonlyRecord<string, unknown>) =>
    Effect.forEach(
        Record.toEntries(entries),
        ([name, value]) =>
            Effect.acquireRelease(
                Effect.sync(() => {
                    const previous = Object.getOwnPropertyDescriptor(globalThis, name);
                    Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
                    return previous;
                }),
                (previous) => Effect.sync(() => (previous === undefined ? Reflect.deleteProperty(globalThis, name) : Object.defineProperty(globalThis, name, previous))),
            ),
        { discard: true },
    );

const stubHostRequire = (modules: Record.ReadonlyRecord<string, unknown>, globals: Record.ReadonlyRecord<string, unknown> = {}) =>
    stubGlobals({
        ...globals,
        require: (id: string) => Record.get(modules, id).pipe(Option.getOrThrowWith(() => new Error(`Cannot find module '${id}'`))),
    });

const runVm = (
    source: string,
    {
        sandbox = {},
        filename = 'host-script.js',
        es5 = false,
        timeout = 5000,
    }: {
        readonly sandbox?: Record.ReadonlyRecord<string, unknown>;
        readonly filename?: string;
        readonly es5?: boolean;
        readonly timeout?: number;
    } = {},
) =>
    Effect.try({
        try: () => {
            const context = createContext({ ...sandbox });
            const stripped = es5 ? Record.fromIterableWith(ES6_GLOBALS, (name) => [name, undefined]) : {};
            Object.assign(context, stripped);
            const result: unknown = runInContext(source, context, { filename, timeout });
            return { result, context };
        },
        catch: (cause) => new Cause.UnknownError(cause, `VM execution failed in ${filename}`),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpHostFixture = {
    stubGlobals,
    stubHostRequire,
    withHostRequire:
        (modules: Record.ReadonlyRecord<string, unknown>, globals: Record.ReadonlyRecord<string, unknown> = {}) =>
        <A, E, R>(effect: Effect.Effect<A, E, R>) =>
            Effect.andThen(stubHostRequire(modules, globals), effect).pipe(Effect.scoped),
    dialogTraps: () =>
        Record.fromIterableWith(DIALOG_NAMES, (name) => [
            name,
            () => {
                throw new Error(`host ${name}`);
            },
        ]),
    runVm,
    runVmDecoded: <A>(source: string, schema: Schema.Decoder<A>, options?: Parameters<typeof runVm>[1]) => runVm(source, options).pipe(Effect.flatMap(({ result, context }) => Effect.map(Schema.decodeUnknownEffect(schema)(result), (decoded) => ({ result: decoded, context })))),
    makeEmitter: (options?: ConstructorParameters<typeof HostEmitter>[0]) => new HostEmitter(options),
    makePeerHost: Effect.fnUntraced(function* (initialLevel: string = 'interactive') {
        const observed = yield* Ref.make<readonly string[]>([]);
        const host = { level: initialLevel };
        return {
            host,
            observe: Effect.suspend(() => Ref.update(observed, Array.append(host.level)).pipe(Effect.as(host.level))),
            seen: Ref.get(observed),
        };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpHostFixture };
