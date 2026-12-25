import { Array, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ancestors = (element: Element): readonly Element[] =>
    Array.unfold(
        Option.some(element),
        Option.map((at) => {
            const root = at.getRootNode();
            return [at, Option.fromNullOr(at.assignedSlot ?? at.parentElement ?? (root instanceof ShadowRoot ? root.host : null))] as const;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { ancestors };
