import { Array, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ancestors = (element: Element): readonly Element[] =>
    Array.unfold(
        Option.some(element),
        Option.map((current) => [current, Option.fromNullOr(current.assignedSlot ?? current.parentElement ?? getShadowHost(current))] as const),
    );

const getShadowHost = (element: Element): Element | null => {
    const root = element.getRootNode();
    return root instanceof ShadowRoot ? root.host : null;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ancestors };
