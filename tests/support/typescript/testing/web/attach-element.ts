import { Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const attachElement = <Tag extends keyof HTMLElementTagNameMap>(tag: Tag, properties: Partial<HTMLElementTagNameMap[Tag]> = {}) =>
    Effect.acquireRelease(
        Effect.sync(() => {
            const element = document.createElement(tag);
            Object.assign(element, properties);
            document.body.append(element);
            return element;
        }),
        (element) => Effect.sync(() => element.remove()),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { attachElement };
