import { Array, Effect, MutableRef, Number, Option, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { scrollContainers } from '#/scroll/containers';

// --- [TYPES] ---------------------------------------------------------------------------

interface Extent {
    readonly start: number;
    readonly end: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const measureScroll = ({ start, end }: Extent, frame: Extent): number => (start < frame.start ? start - frame.start : Number.clamp(end - frame.end, { minimum: 0, maximum: start - frame.start }));

const scrollTo = (node: Element, target: Element, behavior: ScrollBehavior): void =>
    Option.match(
        Array.findFirst(scrollContainers(target.parentElement ?? target), ({ element }) => node.contains(element)),
        {
            onNone: () => undefined,
            onSome: ({ element, free, snapport }) => {
                const { left, right, top, bottom } = target.getBoundingClientRect();
                const viewport = snapport();
                element.scrollBy({ left: free.x ? measureScroll({ start: left, end: right }, { start: viewport.left, end: viewport.right }) : 0, top: free.y ? measureScroll({ start: top, end: bottom }, { start: viewport.top, end: viewport.bottom }) : 0, behavior });
            },
        },
    );

const ScrollReveal = Mount.makeStream('ScrollReveal', { args: { item: Schema.String } }, (node: HTMLElement, { item }) =>
    Stream.callback<never>(
        Effect.fnUntraced(function* () {
            const signal = yield* Effect.abortSignal;
            const revealed = MutableRef.make<Element | null>(null);
            const reveal = (behavior: ScrollBehavior) => {
                const target = node.querySelector(item);
                const previous = MutableRef.getAndSet(revealed, target);
                Option.match(Option.fromNullOr(target === previous ? null : target), { onNone: () => undefined, onSome: (element) => scrollTo(node, element, behavior) });
            };
            const revealAgain = () => {
                MutableRef.set(revealed, null);
                reveal('instant');
            };
            const mutations = new MutationObserver(() => reveal('auto'));
            const hasOpened = MutableRef.make(node.clientWidth === 0 && node.clientHeight === 0);
            const sizes = new ResizeObserver(() => (MutableRef.getAndSet(hasOpened, true) ? revealAgain() : undefined));
            reveal('instant');
            mutations.observe(node, { subtree: true, childList: true, attributes: true });
            sizes.observe(node);
            node.addEventListener('toggle', revealAgain, { signal });
            yield* Effect.addFinalizer(() =>
                Effect.sync(() => {
                    mutations.disconnect();
                    sizes.disconnect();
                }),
            );
        }),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScrollReveal };
