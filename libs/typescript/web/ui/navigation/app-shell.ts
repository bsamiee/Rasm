import { Effect, Option, Schema, Stream } from 'effect';
import { Component, Mount } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Resize } from '#/interaction/resize';
import { SkipLink } from '#/navigation/skip-link';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sticky = Mount.make('AppShellSticky', { args: { selector: Schema.optionalKey(Schema.String), property: Schema.optionalKey(Schema.String), target: Schema.optionalKey(Schema.Literals(['parent', 'document'])) } }, (node: HTMLElement, { selector, property = '--app-shell-sticky', target = 'document' }) => {
    const observed = selector === undefined ? Option.some(node) : Option.fromNullOr(node.querySelector<HTMLElement>(selector));
    const host = target === 'parent' ? node.parentElement : node.ownerDocument.documentElement;
    return Option.match(observed, {
        onNone: () => Effect.succeed(Component.noop),
        onSome: (measured) =>
            Effect.addFinalizer(() =>
                Effect.sync(() => {
                    host?.style.removeProperty(property);
                }),
            ).pipe(
                Effect.andThen(
                    Effect.sync(() => {
                        host?.style.setProperty(property, `${measured.getBoundingClientRect().height}px`);
                    }),
                ),
                Effect.andThen(
                    Resize.observe(measured).pipe(
                        Stream.runForEach(({ height }) =>
                            Effect.sync(() => {
                                host?.style.setProperty(property, `${height}px`);
                            }),
                        ),
                    ),
                ),
                Effect.as(Component.noop),
            ),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppShell = Object.assign(
    Html.component({
        name: 'AppShell',
        props: Schema.Struct({
            sticky: Schema.optionalKey(Schema.Struct({ selector: Schema.String, property: Schema.optionalKey(Schema.String) })),
        }),
        model: Schema.Null,
        message: Schema.Never,
        slots: ['header', 'main', 'footer'],
    }).make({
        init: () => null,
        update: ($) => $.model,
        view: (h) => {
            const main = h.id('main');
            const root = h.div.attr('data-app-shell', '');
            return (h.props.sticky === undefined ? root : root.onMount(sticky(h.props.sticky))).children(
                SkipLink(h, { key: 'skip', props: { target: main } }),
                (h.props.sticky === undefined ? h.header.attr('data-app-shell-header', '').onMount(sticky({ target: 'parent' })) : h.header.attr('data-app-shell-header', '')).children(h.slots.header),
                h.main.attrs({ id: main, tabindex: '-1', 'data-app-shell-main': '' }).children(h.slots.main),
                h.footer.attr('data-app-shell-footer', '').children(h.slots.footer),
            );
        },
    }),
    { sticky },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppShell };
