import { Array, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ancestors = (element: Element): readonly Element[] =>
    Array.unfold(
        Option.some(element),
        Option.map((current) => {
            const root = current.getRootNode();
            return [current, Option.fromNullOr(current.assignedSlot ?? current.parentElement ?? (root instanceof ShadowRoot ? root.host : null))] as const;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { ancestors };
