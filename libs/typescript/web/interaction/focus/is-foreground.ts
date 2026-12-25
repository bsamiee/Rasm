import { Array, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const boxOf = (element: Element): Element => (element.parentElement !== null && getComputedStyle(element).display === 'contents' ? boxOf(element.parentElement) : element);

const isShown = (element: Element) => element.closest('[inert], [aria-hidden="true"]') === null && boxOf(element).checkVisibility({ visibilityProperty: true });

const isForeground = (element: Element): boolean => {
    const root = element.getRootNode();
    const scope = root instanceof ShadowRoot ? root : element.ownerDocument;
    const modal = Array.findLast(scope.querySelectorAll('dialog:modal, [aria-modal="true"]'), isShown);
    return isShown(element) && Option.match(modal, { onNone: () => true, onSome: (open) => open.contains(element) }) && (!(root instanceof ShadowRoot) || isForeground(root.host));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { isForeground };
