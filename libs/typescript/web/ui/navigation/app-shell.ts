import { Array, Effect, Option, Schema } from 'effect';
import { Component, Mount } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { SkipLink } from '#/navigation/skip-link';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sticky = Mount.make('AppShellSticky', { args: { selector: Schema.optionalKey(Schema.String), property: Schema.optionalKey(Schema.String), target: Schema.optionalKey(Schema.Literals(['parent', 'document'])) } }, (node: HTMLElement, { selector, property = '--app-shell-sticky', target = 'document' }) =>
    Effect.acquireRelease(
        Effect.sync(() => {
            const observed = selector === undefined ? Option.some(node) : Option.fromNullOr(node.querySelector<HTMLElement>(selector));
            const host = target === 'parent' ? node.parentElement : node.ownerDocument.documentElement;
            const apply = (blockSize: number) => host?.style.setProperty(property, `${blockSize}px`);
            return Option.map(observed, (measured) => {
                const observer = new ResizeObserver((entries) => {
                    entries.forEach(({ borderBoxSize }) => {
                        const size = Option.match(Array.head(borderBoxSize), { onNone: () => measured.getBoundingClientRect().height, onSome: ({ blockSize }) => blockSize });
                        apply(size);
                    });
                });
                apply(measured.getBoundingClientRect().height);
                observer.observe(measured);
                return observer;
            });
        }),
        (observer) =>
            observer.pipe(
                Option.map((held) => Effect.sync(() => held.disconnect())),
                Effect.transposeOption,
                Effect.asVoid,
            ),
    ).pipe(Effect.as(Component.noop)),
);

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
