import type { Args, Frozen, OnScreen, RenderSurface, SessionEndReason, ThemeSetArgs } from 'claude-code';
import { Context, Effect, Function, HashSet, Layer, Option, PubSub, Record, Ref, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type PlacedRow = { readonly requestId: string; readonly onScreen: Partial<Record.ReadonlyRecord<RenderSurface, Option.Option<OnScreen>>>; readonly fullscreen: boolean };
type ShownTheme = { readonly plugin: string; readonly attributes: Frozen<ThemeSetArgs> };

class SessionState extends Context.Service<SessionState>()('@rasm/claude-mods/host/session-state/SessionState', {
    make: Effect.gen(function* () {
        const placed = yield* SubscriptionRef.make<Record.ReadonlyRecord<string, PlacedRow>>({});
        return {
            placed,
            place: (id: string, requestId: string, change: (row: PlacedRow) => Partial<PlacedRow> = Function.constant({})) =>
                SubscriptionRef.update(placed, (rows) => {
                    const row = Option.getOrElse(
                        Option.filter(Record.get(rows, id), (known) => known.requestId === requestId),
                        (): PlacedRow => ({ requestId, onScreen: {}, fullscreen: false }),
                    );
                    return Record.set(rows, id, { ...row, ...change(row) });
                }),
            drawnPanes: yield* PubSub.unbounded<string>(),
            bands: yield* Ref.make<Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, { readonly label: string; readonly onPress: Effect.Effect<unknown, object> }>>>({}),
            theme: yield* Ref.make<{ readonly standing: Option.Option<ShownTheme>; readonly previews: readonly ShownTheme[] }>({ standing: Option.none(), previews: [] }),
            running: yield* SubscriptionRef.make(HashSet.empty<string | undefined>()),
            completions: yield* PubSub.unbounded<Frozen<Args<'turn.complete'>>>(),
            endings: yield* Ref.make(HashSet.empty<(reason: SessionEndReason) => Effect.Effect<void>>()),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SessionState };
