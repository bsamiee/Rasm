import { Array, Data, Effect, FiberMap, Function, Layer, MutableRef, Option, Predicate, Record, Schema } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { type Subscription, UiAtom } from 'effect/ui';
import { Keyboard } from '#/keyboard';
import { TuiKeymap } from '#/keymap';

// --- [TYPES] ---------------------------------------------------------------------------

type Command = NonNullable<Parameters<TuiKeymap['Service']['register']>[0]['commands']>[number];
type State = { readonly [K in 'title' | 'enabled' | 'checked']?: Command[K] | undefined };

interface Handler<R> {
    readonly state?: State | Atom.Atom<State> | undefined;
    readonly run: Effect.Effect<unknown, never, R>;
}

class TuiCommands<const Name extends string> extends Data.Class<{ readonly prefix: string; readonly table: Record.ReadonlyRecord<Name, Pick<Command, 'title' | 'description' | 'group' | 'keywords'> & { readonly [K in 'shortcuts' | 'recorded' | 'searchable']?: Command[K] | undefined }> }> {
    static readonly shared = UiAtom.share(Keyboard.commands, { name: 'Commands', schema: Schema.Array(Keyboard.Command) });

    static readonly run = (id: string) => TuiKeymap.useSync((keymap) => keymap.run(id));

    #commandsFor(states: Record.ReadonlyRecord<string, State>, run: (name: string) => () => boolean) {
        return Record.toEntries(this.table).flatMap(([name, { shortcuts = [], recorded = true, searchable = true, ...declaration }]) =>
            Option.toArray(Record.get<string, State>(states, name)).map(({ enabled = true, checked = false, title = declaration.title }) => ({ ...declaration, title, id: `${this.prefix}/${name}`, shortcuts, recorded, searchable, enabled, checked, run: run(name) })),
        );
    }

    handle<const Handlers extends Partial<Record.ReadonlyRecord<Name, State & { readonly message: unknown }>>>(handlers: Handlers & Record.ReadonlyRecord<Exclude<keyof Handlers & string, Name>, never>): Subscription.Subscription<NonNullable<Handlers[keyof Handlers & Name]>['message'], TuiKeymap> {
        const states: Record.ReadonlyRecord<string, State & { readonly message: NonNullable<Handlers[keyof Handlers & Name]>['message'] }> = handlers;
        return Keyboard.attach(TuiKeymap, `@rasm/tui/Commands/${this.prefix}`, states, (run) => ({ commands: this.#commandsFor(states, run) }));
    }

    layer<R>(handlers: Partial<Record.ReadonlyRecord<Name, Handler<R>>>): Layer.Layer<never, never, TuiKeymap | AtomRegistry.AtomRegistry | R> {
        const handlersByName: Record.ReadonlyRecord<string, Handler<R> | undefined> = handlers;
        const effects = Record.filter(handlersByName, Predicate.isNotUndefined);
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
                const registration = MutableRef.make<() => void>(Function.constVoid);
                const register = (current: Record.ReadonlyRecord<string, State>) => {
                    MutableRef.getAndSet(registration, keymap.register({ scope, commands: this.#commandsFor(current, start) }))();
                };
                yield* Effect.addFinalizer(() => Effect.sync(() => MutableRef.get(registration)()));
                yield* Effect.acquireRelease(
                    Effect.sync(() => registry.subscribe(states, register, { immediate: true })),
                    Effect.sync,
                );
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiCommands };
