import { Context, Effect, Layer, Option, Predicate, type Schema, SynchronizedRef } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { SwitchError } from '#/error';
import type manifest from '#/manifest.json';
import { Opened, Step } from '#/messages';
import { Page } from '#/tabs/page';
import { activate, active, type Card, neighbor, Recency } from '#/tabs/recency';

// --- [TYPES] ---------------------------------------------------------------------------

type Session = Option.Option<{ readonly host: number; readonly key: string; readonly by: number; readonly held: boolean }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = { 'cycle-forward': 1, 'cycle-backward': -1 } as const satisfies Record<keyof typeof manifest.commands, number>;

// --- [SERVICES] ------------------------------------------------------------------------

class Switching extends Context.Service<
    Switching,
    {
        readonly command: (by: number, held: boolean, tab: Option.Option<chrome.tabs.Tab>) => Effect.Effect<void, SwitchError | Schema.SchemaError>;
        readonly released: (key: string) => Effect.Effect<void, SwitchError | Schema.SchemaError>;
        readonly ready: (key: string) => Effect.Effect<Option.Option<typeof Opened.Type>>;
    }
>()('@rasm/varaq/tabs/session/Switching') {
    static readonly layer: Layer.Layer<Switching, never, Recency> = Layer.effect(
        Switching,
        Effect.gen(function* () {
            const recency = yield* Recency;
            const random = yield* SecureRandom.SecureRandom;
            const session = yield* SynchronizedRef.make<Session>(Option.none());

            const switched = (current: number, by: number) => Effect.flatMap(recency.cards(current), (cards) => activate(neighbor(cards, cards.findIndex(({ tab }) => tab.id === current), by)));

            const taken = Effect.fnUntraced(function* (key: string) {
                const opening = Option.filter(yield* SynchronizedRef.get(session), (held) => held.key === key);
                return Option.isNone(opening) ? opening : Option.filter(yield* SynchronizedRef.getAndUpdate(session, Option.filter((held) => held.key !== key)), (held) => held.key === key);
            });

            const released = (key: string) =>
                Effect.flatMap(
                    taken(key),
                    Option.match({
                        onNone: () => Effect.void,
                        onSome: ({ host, by }) =>
                            switched(host, by).pipe(
                                Effect.when(Effect.map(active({ lastFocusedWindow: true }), (tab) => Option.exists(tab, ({ id }) => id === host))),
                                Effect.ensuring(Page.close(host, key, false).pipe(Effect.ignore)),
                                Effect.asVoid,
                            ),
                    }),
                );

            const press = (from: Effect.Effect<Option.Option<Card['tab']>, SwitchError>, by: number, held: boolean, answer: Effect.Effect<Option.Option<boolean>>): Effect.Effect<void, SwitchError | Schema.SchemaError> =>
                Effect.flatMap(
                    from,
                    Option.match({
                        onNone: () => switched(browser.tabs.TAB_ID_NONE, by),
                        onSome: ({ id: host }) =>
                            SynchronizedRef.modifyEffect(
                                session,
                                Effect.fnUntraced(function* (opening: Session): Effect.fn.Return<readonly [Effect.Effect<void, SwitchError | Schema.SchemaError>, Session]> {
                                    if (Option.isSome(opening)) {
                                        return opening.value.host === host
                                            ? [Effect.void, Option.some({ ...opening.value, by: opening.value.by + by })]
                                            : [Effect.all([Page.close(opening.value.host, opening.value.key, false).pipe(Effect.ignore), press(from, by, held, answer)], { concurrency: 'unbounded', discard: true }), Option.none()];
                                    }
                                    const live = yield* answer;
                                    if (Option.isSome(live)) {
                                        return [live.value ? Effect.void : press(active({ lastFocusedWindow: true }), by, held, Effect.succeedNone), opening];
                                    }
                                    const key = yield* random.uuidV4();
                                    return [Page.open(host, key, held).pipe(Effect.ignore, Effect.andThen(released(key))), Option.some({ host, key, by, held })];
                                }),
                            ).pipe(Effect.flatten),
                    }),
                );

            return Switching.of({
                command: (by, held, tab) =>
                    press(Option.match(Option.filter(tab, ({ windowId }) => windowId !== browser.windows.WINDOW_ID_NONE), { onNone: () => Effect.succeedNone, onSome: ({ windowId }) => active({ windowId }) }), by, held, asked(Step.make({ by }))),
                released,
                ready: (key) => Effect.map(taken(key), Option.map(({ by, held }) => Opened.make({ by, held }))),
            });
        }),
    ).pipe(Layer.provide(SecureRandom.layerWebCrypto));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const asked = (step: typeof Step.Type): Effect.Effect<Option.Option<boolean>> =>
    Effect.suspend(() => {
        const answer = browser.runtime.sendMessage<typeof Step.Type, unknown>(step);
        return Effect.tryPromise({ try: () => answer, catch: SwitchError.of({ _tag: 'Unhosted' }, 'switcher') });
    }).pipe(
        Effect.map(Option.liftPredicate(Predicate.isBoolean)),
        Effect.orElseSucceed(() => Option.none()),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { DIRECTIONS, Switching };
