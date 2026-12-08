import { Array, Effect, Function, Option, Schema } from 'effect';
import { Component, Mount } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { SkipLink } from '#/navigation/skip-link';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Sticky = Mount.make('AppShellSticky', {}, (node: HTMLElement) =>
    Effect.acquireRelease(
        Effect.sync(() => {
            const observer = new ResizeObserver((entries) => {
                entries.forEach(({ borderBoxSize }) => {
                    Option.match(Array.head(borderBoxSize), { onNone: Function.constVoid, onSome: ({ blockSize }) => node.parentElement?.style.setProperty('--app-shell-sticky', `${blockSize}px`) });
                });
            });
            observer.observe(node);
            return observer;
        }),
        (observer) =>
            Effect.sync(() => {
                observer.disconnect();
            }),
    ).pipe(Effect.as(Component.noop)),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppShell = Html.component({
    name: 'AppShell',
    model: Schema.Null,
    message: Schema.Never,
    slots: ['header', 'main', 'footer'],
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const main = h.id('main');
        return h.div
            .attr('data-app-shell', '')
            .children(
                SkipLink(h, { key: 'skip', props: { target: main } }),
                h.header.attr('data-app-shell-header', '').onMount(Sticky()).children(h.slots.header),
                h.main.attrs({ id: main, tabindex: '-1', 'data-app-shell-main': '' }).children(h.slots.main),
                h.footer.attr('data-app-shell-footer', '').children(h.slots.footer),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppShell };
