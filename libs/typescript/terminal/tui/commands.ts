import { Array, Data, Effect, FiberMap, Layer, Option, Record, Schema, ScopedRef, Stream } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { type Subscription, UiAtom } from 'effect/ui';
import { Keyboard } from '#/keyboard';
import { TuiKeymap } from '#/keymap';

// --- [TYPES] ---------------------------------------------------------------------------

interface Declaration {
    readonly title: string;
    readonly description?: string | undefined;
    readonly group?: string | undefined;
    readonly keywords?: readonly string[] | undefined;
    readonly shortcuts?: readonly (string | { readonly action: Extract<Parameters<typeof TuiKeymap.keys>[0], string> })[] | undefined;
    readonly recorded?: boolean | undefined;
    readonly searchable?: boolean | undefined;
}

interface State {
    readonly title?: string | undefined;
    readonly enabled?: boolean | undefined;
    readonly checked?: boolean | undefined;
}

class TuiCommands<const Name extends string> extends Data.Class<{ readonly prefix: string; readonly table: Record.ReadonlyRecord<Name, Declaration> }> {
    static readonly shared = UiAtom.share(Keyboard.commands, { name: 'Commands', schema: Schema.Array(Keyboard.Command) });

    static readonly run = (id: string) => TuiKeymap.useSync((keymap) => keymap.run(id));

    #commandsFor(states: Record.ReadonlyRecord<string, State>, run: (name: string) => () => boolean) {
        const entries: readonly (readonly [string, Declaration])[] = globalThis.Object.entries(this.table);
        return Record.toEntries(states).flatMap(([name, { enabled = true, checked = false, ...state }]) =>
            Option.toArray(Array.findFirst(entries, ([declared]) => declared === name)).map(([, { shortcuts = [], recorded = true, searchable = true, ...declaration }]) => ({
                ...declaration,
                title: state.title ?? declaration.title,
                id: `${this.prefix}/${name}`,
                shortcuts,
                recorded,
                searchable,
                enabled,
                checked,
                run: run(name),
            })),
        );
    }

    handle<const Handlers extends Partial<Record.ReadonlyRecord<Name, State & { readonly message: unknown }>>>(handlers: Handlers & Record.ReadonlyRecord<Exclude<keyof Handlers & string, Name>, never>): Subscription.Subscription<NonNullable<Handlers[keyof Handlers & Name]>['message'], TuiKeymap> {
        const states: Record.ReadonlyRecord<string, State & { readonly message: NonNullable<Handlers[keyof Handlers & Name]>['message'] }> = handlers;
        return Keyboard.attach(TuiKeymap, `@rasm/tui/Commands/${this.prefix}`, states, (run) => ({ commands: this.#commandsFor(states, run) }));
    }

    layer<R>(handlers: Partial<Record.ReadonlyRecord<Name, { readonly state?: State | Atom.Atom<State> | undefined; readonly run: Effect.Effect<unknown, never, R> }>>): Layer.Layer<never, never, TuiKeymap | AtomRegistry.AtomRegistry | R> {
        const handlersByName: Record.ReadonlyRecord<string, { readonly state?: State | Atom.Atom<State> | undefined; readonly run: Effect.Effect<unknown, never, R> } | undefined> = handlers;
        const effects = Record.getSomes(Record.map(handlersByName, Option.fromUndefinedOr));
        const states = Atom.make((get) => Record.map(effects, ({ state = {} }) => (Atom.isAtom(state) ? get(state) : state)));
        return Layer.effectDiscard(
            Effect.gen({ self: this }, function* () {
                const keymap = yield* TuiKeymap;
                const scope = yield* Keyboard.Scope;
                const registry = yield* AtomRegistry.AtomRegistry;
                const fork = yield* FiberMap.makeRuntime<R, string>();
                const start = (name: string) => () => {
                    Array.fromNullishOr(effects[name]).forEach(({ run }) => {
                        fork(
                            name,
                            Effect.tapDefect(run, (defect) => Effect.logError(defect).pipe(Effect.annotateLogs('command', `${this.prefix}/${name}`))),
                            { onlyIfMissing: true },
                        );
                    });
                    return true;
                };
                const register = Effect.acquireRelease(
                    Effect.sync(() => keymap.register({ scope, commands: this.#commandsFor(registry.get(states), start) })),
                    (detach) => Effect.sync(detach),
                );
                const registered = yield* ScopedRef.fromAcquire(register);
                yield* AtomRegistry.toStream(registry, states).pipe(
                    Stream.runForEach(() => ScopedRef.set(registered, register)),
                    Effect.forkScoped({ startImmediately: true }),
                );
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiCommands };
