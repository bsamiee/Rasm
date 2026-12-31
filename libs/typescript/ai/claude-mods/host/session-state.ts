import type { Args, Frozen, OnScreen, RenderSurface, ThemeSetArgs } from 'claude-code';
import { Context, Effect, Function, HashSet, Layer, Option, PubSub, Record, Ref, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type PlacedRow = { readonly requestId: string; readonly onScreen: Partial<Record.ReadonlyRecord<RenderSurface, Option.Option<OnScreen>>>; readonly fullscreen: boolean };
type ShownTheme = { readonly plugin: string; readonly attributes: Frozen<ThemeSetArgs> };

class SessionState extends Context.Service<SessionState>()('@rasm/claude-mods/host/session-state/SessionState', {
    make: Effect.gen(function* () {
        const handlers = <A>(message: string) =>
            Effect.map(Ref.make(HashSet.empty<(fact: A) => Effect.Effect<void>>()), (listeners) => ({
                subscribe: <R>(run: (fact: A) => Effect.Effect<unknown, object, R>) =>
                    Effect.flatMap(Effect.context<R>(), (context) => {
                        const handler = (fact: A) => run(fact).pipe(Effect.ignore({ log: 'Warn', message }), Effect.provideContext(context));
                        return Effect.acquireRelease(Ref.update(listeners, HashSet.add(handler)), () => Ref.update(listeners, HashSet.remove(handler)));
                    }),
                publish: (fact: A) =>
                    Effect.flatMap(
                        Ref.get(listeners),
                        Effect.forEach((handler) => handler(fact), { concurrency: 'unbounded', discard: true }),
                    ),
            }));

        const placedRows = yield* SubscriptionRef.make<Record.ReadonlyRecord<string, PlacedRow>>({});
        return {
            placedRows,
            place: (id: string, requestId: string, change: (row: PlacedRow) => Partial<PlacedRow> = Function.constant({})) =>
                SubscriptionRef.update(placedRows, (rows) => {
                    const row = Option.getOrElse(
                        Option.filter(Record.get(rows, id), (candidate) => candidate.requestId === requestId),
                        (): PlacedRow => ({ requestId, onScreen: {}, fullscreen: false }),
                    );
                    return Record.set(rows, id, { ...row, ...change(row) });
                }),
            drawnPanes: yield* PubSub.unbounded<string>(),
            bands: yield* Ref.make<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, { readonly label: string; readonly onPress: Effect.Effect<unknown, object> }>>>({}),
            theme: yield* Ref.make<{ readonly standing: Option.Option<ShownTheme>; readonly previews: readonly ShownTheme[] }>({ standing: Option.none(), previews: [] }),
            running: yield* SubscriptionRef.make(HashSet.empty<string | undefined>()),
            completions: yield* PubSub.unbounded<Frozen<Args<'turn.complete'>>>(),
            compactions: yield* handlers<Args<'session.compact'>['trigger']>('work after a compaction failed'),
            endings: yield* handlers<Frozen<Args<'session.end'>>>('work at the end of the session failed'),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SessionState };
