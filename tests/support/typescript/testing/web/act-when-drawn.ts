import { Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const actWhenDrawn = Effect.fnUntraced(function* <Answer>(selector: string, act: (element: HTMLElement) => Answer) {
    const { promise, resolve } = Promise.withResolvers<Answer>();
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            const observer = new MutationObserver(() => {
                const element = document.querySelector<HTMLElement>(selector);
                if (element !== null) {
                    observer.disconnect();
                    resolve(act(element));
                }
            });
            observer.observe(document.body, { attributes: true, childList: true, subtree: true });
            return observer;
        }),
        (observer) => Effect.sync(() => observer.disconnect()),
    );
    return { answer: Effect.promise(() => promise) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { actWhenDrawn };
