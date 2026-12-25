import { Array, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const above = (element: Element): Option.Option<Element> => {
    const root = element.getRootNode();
    return Option.fromNullOr(element.parentElement ?? (root instanceof ShadowRoot ? root.host : null));
};

const scrolls = (element: Element): boolean => {
    const { overflowX, overflowY } = getComputedStyle(element);
    const free = (overflow: string) => overflow === 'auto' || overflow === 'scroll';
    return element === element.ownerDocument.scrollingElement || (free(overflowY) && element.scrollHeight > element.clientHeight) || (free(overflowX) && element.scrollWidth > element.clientWidth);
};

const frameOf = (element: Element) => (element === element.ownerDocument.scrollingElement ? new DOMRect(0, 0, innerWidth, innerHeight) : element.getBoundingClientRect());

const scrollers = (node: Element) =>
    Array.unfold(
        Option.some(node),
        Option.map((element) => [element, above(element)] as const),
    )
        .filter(scrolls)
        .map((element) => ({ element, frame: () => frameOf(element) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { scrollers };
