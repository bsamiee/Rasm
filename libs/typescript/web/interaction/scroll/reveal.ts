import { Array, Effect, MutableRef, Number, Option, Schema } from 'effect';
import { Component, Mount } from 'effect/ui';
import { scrollers } from '#/scroll/scrollers';

// --- [TYPES] ---------------------------------------------------------------------------

interface Extent {
    readonly start: number;
    readonly end: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const measureScroll = ({ start, end }: Extent, frame: Extent): number => (start < frame.start ? start - frame.start : Number.clamp(end - frame.end, { minimum: 0, maximum: start - frame.start }));

const scrollTo = (node: Element, target: Element, behavior: ScrollBehavior): void =>
    Option.match(
        Array.findFirst(scrollers(target.parentElement ?? target), ({ element }) => node.contains(element)),
        {
            onNone: () => undefined,
            onSome: ({ element, free, frame }) => {
                const { left, right, top, bottom } = target.getBoundingClientRect();
                const viewport = frame();
                element.scrollBy({ left: free.x ? measureScroll({ start: left, end: right }, { start: viewport.left, end: viewport.right }) : 0, top: free.y ? measureScroll({ start: top, end: bottom }, { start: viewport.top, end: viewport.bottom }) : 0, behavior });
            },
        },
    );

const ScrollReveal = Mount.make('ScrollReveal', { args: { item: Schema.String } }, (node: HTMLElement, { item }) =>
    Effect.gen(function* () {
        const signal = yield* Effect.abortSignal;
        const revealed = MutableRef.make<Element | null>(null);
        const reveal = (behavior: ScrollBehavior) => {
            const target = node.querySelector(item);
            const previous = MutableRef.getAndSet(revealed, target);
            Option.match(Option.fromNullOr(target === previous ? null : target), { onNone: () => undefined, onSome: (element) => scrollTo(node, element, behavior) });
        };
        const observer = new MutationObserver(() => reveal('auto'));
        reveal('instant');
        observer.observe(node, { subtree: true, childList: true, attributes: true });
        node.addEventListener(
            'toggle',
            ({ target }) => {
                MutableRef.set(revealed, target === node ? null : MutableRef.get(revealed));
                reveal('instant');
            },
            { signal },
        );
        yield* Effect.addFinalizer(() => Effect.sync(() => observer.disconnect()));
        return Component.noop;
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScrollReveal };
