import { Array, Effect, MutableRef, Number, Option, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { scrollContainers } from '#/scroll/containers';

// --- [OPERATIONS] ----------------------------------------------------------------------

const scrollTo = (node: Element, target: Element, behavior: ScrollBehavior) =>
    Option.map(
        Array.findFirst(scrollContainers(target.parentElement ?? target), ({ element }) => node.contains(element)),
        ({ element, free, snapport }) => {
            const rect = target.getBoundingClientRect();
            const viewport = snapport();
            const distance = (start: 'left' | 'top', end: 'right' | 'bottom') => {
                const maximum = rect[start] - viewport[start];
                return maximum < 0 ? maximum : Number.clamp(rect[end] - viewport[end], { minimum: 0, maximum });
            };
            element.scrollBy({ left: free.x ? distance('left', 'right') : 0, top: free.y ? distance('top', 'bottom') : 0, behavior });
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
                Option.flatMap(Option.fromNullOr(target === previous ? null : target), (element) => scrollTo(node, element, behavior));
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
