import type { OpenTui } from '@effect/ui-opentui';
import { type CliRenderer, CliRenderEvents, type KeyEvent, type Renderable, TextAttributes } from '@opentui/core';
import type { Keymap } from '@opentui/keymap';
import { registerBaseLayoutFallback, registerEmacsBindings, registerEscapeClearsPendingSequence, registerModBindings } from '@opentui/keymap/addons/opentui';
import { createDefaultOpenTuiKeymap } from '@opentui/keymap/opentui';
import { Array, Context, Effect, Function, Layer, Option, Schema } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Subscription, UiAtom } from 'effect/ui';
import type { Theme } from '#/theme';

// --- [MODELS] --------------------------------------------------------------------------

const Hints = Schema.Struct({
    active: Schema.Array(Schema.Struct({ keys: Schema.String, label: Schema.String, continues: Schema.Boolean })),
    pending: Schema.Array(Schema.String),
});

// --- [SERVICES] ------------------------------------------------------------------------

class KeyMap extends Context.Service<KeyMap, Keymap<Renderable, KeyEvent>>()('@rasm/tui/keymap') {
    // --- [STATE]

    static readonly hints = Atom.make<(typeof Hints)['Type']>({ active: [], pending: [] }).pipe(Atom.keepAlive);

    static readonly shared = UiAtom.share(KeyMap.hints, { name: 'KeyMap', schema: Hints });

    // --- [LAYERS]

    static readonly layer = (renderer: CliRenderer) =>
        Layer.effect(
            KeyMap,
            Effect.gen(function* () {
                const keymap = createDefaultOpenTuiKeymap(renderer);
                const registry = yield* AtomRegistry.AtomRegistry;
                const navigating = {
                    get: () => renderer.currentFocusedEditor === null,
                    subscribe: (onChange: () => void) => {
                        renderer.on(CliRenderEvents.FOCUSED_EDITOR, onChange);
                        return () => {
                            renderer.off(CliRenderEvents.FOCUSED_EDITOR, onChange);
                        };
                    },
                };
                const publish = () =>
                    registry.set(KeyMap.hints, {
                        active: keymap.getActiveKeys({ includeMetadata: true, includeBindings: true }).flatMap(({ display, continues, bindingAttrs, bindings = [] }) =>
                            Option.liftPredicate(
                                (continues ? bindings.map(({ attrs }) => attrs) : [bindingAttrs]).flatMap((attrs) => Option.toArray(Option.liftPredicate(attrs?.['desc'], Schema.is(Schema.String)))),
                                Array.isReadonlyArrayNonEmpty,
                            ).pipe(Option.match({ onNone: () => [], onSome: (labels) => [{ keys: display, label: Array.dedupe(labels).join('/'), continues }] })),
                        ),
                        pending: keymap.getPendingSequence().map(({ display }) => display),
                    });
                yield* Effect.acquireRelease(
                    Effect.sync(() => [
                        registerEmacsBindings(keymap),
                        registerModBindings(keymap),
                        registerEscapeClearsPendingSequence(keymap),
                        registerBaseLayoutFallback(keymap),
                        keymap.registerBindingFields({ whileTyping: (value, context) => Option.liftPredicate(value, (held) => held !== true).pipe(Option.match({ onNone: Function.constVoid, onSome: () => context.activeWhen(navigating) })) }),
                        keymap.on('state', publish),
                        keymap.on('pendingSequence', publish),
                    ]),
                    (detach) => Effect.forEach(detach, (off) => Effect.sync(off), { discard: true }),
                );
                publish();
                return keymap;
            }),
        );

    // --- [OPERATIONS]

    static readonly subscribe = <const Rows extends readonly { readonly key: string; readonly message: unknown; readonly desc?: string; readonly whileTyping?: boolean }[]>(bindings: Rows, priority = 0): Subscription.Subscription<Rows[number]['message'], KeyMap> =>
        Subscription.direct('@rasm/tui/KeyMap', [priority, ...bindings.map(({ key }) => key)], bindings, (context, { drawn, emit, enter }) =>
            Context.get(context, KeyMap).registerLayer({
                priority,
                bindings: bindings.map(({ key, desc, whileTyping = false }, index) => ({
                    key,
                    whileTyping,
                    ...(desc === undefined ? {} : { desc }),
                    cmd: () => {
                        enter((latest) => {
                            Array.get(latest, index).pipe(Option.filter(drawn), Option.match({ onNone: Function.constVoid, onSome: ({ message }) => emit(message) }));
                        });
                        return drawn();
                    },
                })),
            }),
        );

    static readonly cycle = <A>(order: Array.NonEmptyReadonlyArray<A>, current: A, step: number): A => Array.getUnsafe(order, (Math.max(0, order.indexOf(current)) + step + order.length) % order.length);

    static readonly help = <M>(h: OpenTui.H<M>, hints: (typeof Hints)['Type'], theme: Theme) =>
        h.box.style({ flexDirection: 'row', gap: 2 }).children(
            Array.isReadonlyArrayNonEmpty(hints.pending) && h.text.style(theme.text('accent', TextAttributes.BOLD)).children(hints.pending.join(' ')),
            hints.active.map(({ keys, label, continues }) =>
                h.text
                    .key(`${keys}:${label}`)
                    .style(theme.text('muted'))
                    .children(h.span.style(theme.text(continues ? 'accent' : 'foreground', TextAttributes.BOLD)).children(keys), ` ${label}`),
            ),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyMap };
