import { Array, Option } from 'effect';
import { ancestors } from '#/ancestors';
import { Boxes } from '#/boxes';

// --- [VALUES] --------------------------------------------------------------------------

const paddings = ['scrollPaddingLeft', 'scrollPaddingTop', 'scrollPaddingRight', 'scrollPaddingBottom'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const parentsOf = (element: Element, above: readonly Element[]): readonly Element[] => {
    const isOnTop = element.matches(':popover-open');
    const isDetached = above.length > 0 && (isOnTop || getComputedStyle(element).position === 'fixed');
    const around = isDetached && !isOnTop && element instanceof HTMLElement ? element.offsetParent : null;
    const parents = isDetached ? Array.fromNullishOr(around ?? element.ownerDocument.scrollingElement).flatMap(ancestors) : above;
    return element.matches(':modal') ? [] : parents;
};

const freedom = (element: Element): { readonly x: boolean; readonly y: boolean } => {
    const { documentElement, body, scrollingElement } = element.ownerDocument;
    const isPage = element === scrollingElement;
    const ruling = getComputedStyle(documentElement).overflow === 'visible' ? body : documentElement;
    const { overflowX, overflowY } = getComputedStyle(isPage ? ruling : element);
    const scrolls = (overflow: string) => (isPage ? overflow !== 'hidden' && overflow !== 'clip' : element !== ruling && (overflow === 'auto' || overflow === 'scroll'));
    return { x: scrolls(overflowX) && element.scrollWidth > element.clientWidth, y: scrolls(overflowY) && element.scrollHeight > element.clientHeight };
};

const screenOf = ({ ownerDocument: { defaultView, documentElement } }: Element): DOMRect => {
    const { visualViewport, innerWidth, innerHeight } = defaultView ?? globalThis;
    const { left, top } = documentElement.getBoundingClientRect();
    const { pageLeft = -left, pageTop = -top, width = innerWidth, height = innerHeight } = visualViewport ?? {};
    return new DOMRect(pageLeft + left, pageTop + top, width, height);
};

const snapportOf = (element: Element, box: DOMRect): DOMRect => {
    const style = getComputedStyle(element);
    const [left = 0, top = 0, right = 0, bottom = 0] = paddings.map((side, index) => (Number.parseFloat(style[side]) || 0) * (style[side].endsWith('%') ? (index % 2 === 0 ? element.clientWidth : element.clientHeight) / 100 : 1));
    return new DOMRect(box.x + left, box.y + top, box.width - left - right, box.height - top - bottom);
};

const scrollContainers = (node: Element) =>
    Array.unfold(ancestors(node), ([element, ...above]) => (element === undefined ? Option.none() : Option.some([element, parentsOf(element, above)] as const))).flatMap((element) => {
        const isPage = element === element.ownerDocument.scrollingElement;
        const free = freedom(element);
        const snapport = () => snapportOf(element, isPage ? screenOf(element) : element.getBoundingClientRect());
        return isPage || free.x || free.y ? [{ element, free, snapport, visible: (): Pick<DOMRect, 'left' | 'top' | 'right' | 'bottom'> => Boxes.meet([snapport(), screenOf(element)]) }] : [];
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { scrollContainers };
