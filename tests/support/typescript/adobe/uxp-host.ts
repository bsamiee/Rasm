import { createContext, runInContext } from 'node:vm';
import { Array, Cause, Deferred, Effect, Function, Layer, Option, Record, Ref, Schema } from 'effect';
import { assert, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ES6_GLOBALS = ['Promise', 'Proxy', 'Reflect', 'Symbol', 'Map', 'Set', 'WeakMap', 'WeakSet', 'BigInt', 'Atomics', 'SharedArrayBuffer'] as const;
const DIALOG_NAMES = ['alert', 'confirm', 'prompt'] as const;

// --- [SERVICES] ------------------------------------------------------------------------

class HostEmitter extends EventTarget {
    readonly #accepts: (event: string) => boolean;
    readonly #listeners = new Map<string, Set<EventListenerOrEventListenerObject>>();
    readonly #onAdd: ((type: string) => void) | undefined;
    readonly #onRemove: ((type: string) => void) | undefined;

    constructor({
        accepts = true,
        onAdd,
        onRemove,
    }: {
        readonly accepts?: boolean | ((event: string) => boolean);
        readonly onAdd?: (type: string) => void;
        readonly onRemove?: (type: string) => void;
    } = {}) {
        super();
        this.#accepts = typeof accepts === 'function' ? accepts : () => accepts;
        this.#onAdd = onAdd;
        this.#onRemove = onRemove;
    }

    subscribeToEvent(name: string) {
        return this.#accepts(name);
    }

    override addEventListener(type: string, callback: EventListenerOrEventListenerObject | null, options?: AddEventListenerOptions | boolean) {
        super.addEventListener(type, callback, options);
        Option.match(Option.fromNullishOr(callback), {
            onNone: Function.constVoid,
            onSome: (listener) => {
                const held = this.#listeners.get(type) ?? new Set<EventListenerOrEventListenerObject>();
                held.add(listener);
                this.#listeners.set(type, held);
            },
        });
        this.#onAdd?.(type);
    }

    override removeEventListener(type: string, callback: EventListenerOrEventListenerObject | null, options?: AddEventListenerOptions | boolean) {
        super.removeEventListener(type, callback, options);
        Option.match(Option.fromNullishOr(callback), {
            onNone: Function.constVoid,
            onSome: (listener) => {
                this.#listeners.get(type)?.delete(listener);
            },
        });
        this.#onRemove?.(type);
    }

    listenerCount(type?: string) {
        return type === undefined ? [...this.#listeners.values()].reduce((sum, set) => sum + set.size, 0) : (this.#listeners.get(type)?.size ?? 0);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const stubGlobals = (entries: Record.ReadonlyRecord<string, unknown>) =>
    Effect.acquireRelease(
        Effect.sync(() => {
            Record.toEntries(entries).forEach(([name, value]) => {
                vi.stubGlobal(name, value);
            });
        }),
        () =>
            Effect.sync(() => {
                vi.unstubAllGlobals();
            }),
    );

const stubHostRequire = (modules: Record.ReadonlyRecord<string, unknown>, globals: Record.ReadonlyRecord<string, unknown> = {}) =>
    stubGlobals({
        ...globals,
        require: (id: string) => Record.get(modules, id).pipe(Option.getOrThrowWith(() => new Error(`Cannot find module '${id}'`))),
    });

const dialogTraps = () =>
    Record.fromIterableWith(DIALOG_NAMES, (name) => [
        name,
        () => {
            throw new Error(`host ${name}`);
        },
    ]);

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

const runVmDecoded = <A>(source: string, schema: Schema.Decoder<A>, options?: Parameters<typeof runVm>[1]) => runVm(source, options).pipe(Effect.flatMap(({ result, context }) => Effect.map(Schema.decodeUnknownEffect(schema)(result), (decoded) => ({ result: decoded, context }))));

const makePeerHost = Effect.fnUntraced(function* (initialLevel: string = 'interactive') {
    const subscribed = yield* Deferred.make<void>();
    const observed = yield* Ref.make<readonly string[]>([]);
    const host = { level: initialLevel };
    return {
        host,
        subscribed,
        observe: Effect.suspend(() => Ref.update(observed, Array.append(host.level)).pipe(Effect.as(host.level))),
        seen: Ref.get(observed),
        markSubscribed: Deferred.succeed(subscribed, undefined),
    };
});

const verifyContainment = Effect.fnUntraced(function* <E>(
    containment: {
        readonly resolve: (specifier: unknown) => Effect.Effect<unknown, E>;
        readonly reference: (item: unknown) => Effect.Effect<unknown, E>;
    },
    items: readonly { readonly item: unknown; readonly specifier: unknown }[],
) {
    yield* Effect.forEach(
        items,
        Effect.fnUntraced(function* ({ item, specifier }) {
            assert.strictEqual(yield* containment.resolve(specifier), item);
            assert.deepStrictEqual(yield* containment.reference(item), specifier);
        }),
        { discard: true },
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const UxpHostFixture = {
    HostEmitter,
    stubGlobals,
    stubHostRequire,
    layerHostRequire: (modules: Record.ReadonlyRecord<string, unknown>, globals: Record.ReadonlyRecord<string, unknown> = {}) => Layer.effectDiscard(stubHostRequire(modules, globals)),
    withHostRequire:
        (modules: Record.ReadonlyRecord<string, unknown>, globals: Record.ReadonlyRecord<string, unknown> = {}) =>
        <A, E, R>(effect: Effect.Effect<A, E, R>) =>
            Effect.andThen(stubHostRequire(modules, globals), effect).pipe(Effect.scoped),
    dialogTraps,
    runVm,
    runVmDecoded,
    makeEmitter: (options?: ConstructorParameters<typeof HostEmitter>[0]) => new HostEmitter(options),
    makePeerHost,
    verifyContainment,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpHostFixture };
