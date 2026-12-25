import { Array, Option } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const paddings = ['scrollPaddingLeft', 'scrollPaddingTop', 'scrollPaddingRight', 'scrollPaddingBottom'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const above = (element: Element): Option.Option<Element> => {
    const root = element.getRootNode();
    const parent = element.parentElement ?? (root instanceof ShadowRoot ? root.host : null);
    const isDetached = getComputedStyle(element).position === 'fixed' || element.matches(':popover-open');
    const next = isDetached ? element.ownerDocument.scrollingElement : parent;
    return Option.fromNullOr(element.matches(':modal') || next === element ? null : next);
};

const freedom = (element: Element): { readonly x: boolean; readonly y: boolean } => {
    const { documentElement, body, scrollingElement } = element.ownerDocument;
    const isPage = element === scrollingElement;
    const own = getComputedStyle(isPage ? documentElement : element);
    const { overflowX, overflowY } = isPage && own.overflow === 'visible' ? getComputedStyle(body) : own;
    const scrolls = (overflow: string) => (isPage ? overflow !== 'hidden' && overflow !== 'clip' : overflow === 'auto' || overflow === 'scroll');
    return { x: scrolls(overflowX) && element.scrollWidth > element.clientWidth, y: scrolls(overflowY) && element.scrollHeight > element.clientHeight };
};

const frameOf = (element: Element, isPage: boolean): DOMRect => {
    const { offsetLeft = 0, offsetTop = 0, width = innerWidth, height = innerHeight } = visualViewport ?? {};
    const box = isPage ? new DOMRect(offsetLeft, offsetTop, width, height) : element.getBoundingClientRect();
    const style = getComputedStyle(element);
    const [left = 0, top = 0, right = 0, bottom = 0] = paddings.map((side, index) => (Number.parseFloat(style[side]) || 0) * (style[side].endsWith('%') ? (index % 2 === 0 ? element.clientWidth : element.clientHeight) / 100 : 1));
    return new DOMRect(box.x + left, box.y + top, box.width - left - right, box.height - top - bottom);
};

const scrollers = (node: Element) =>
    Array.unfold(
        Option.some(node),
        Option.map((element) => [element, above(element)] as const),
    ).flatMap((element) => {
        const isPage = element === element.ownerDocument.scrollingElement;
        const free = freedom(element);
        return isPage || free.x || free.y ? [{ element, free, frame: () => frameOf(element, isPage) }] : [];
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { scrollers };
