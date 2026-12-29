import { Deferred, Effect, Result } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const actWhenDrawn = Effect.fnUntraced(function* <Answer>(target: string | (() => Element | null | undefined), act: (element: HTMLElement) => Answer) {
    const answer = yield* Deferred.make<Answer>();
    const find = typeof target === 'string' ? () => document.querySelector(target) : target;
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            const observer = new MutationObserver(() => {
                const element = find();
                if (element instanceof HTMLElement) {
                    Deferred.doneUnsafe(
                        answer,
                        Result.try(() => {
                            observer.disconnect();
                            return act(element);
                        }).pipe(Result.match({ onFailure: Effect.die, onSuccess: Effect.succeed })),
                    );
                }
            });
            observer.observe(document.body, { attributes: true, childList: true, subtree: true });
            return observer;
        }),
        (observer) => Effect.sync(() => observer.disconnect()),
    );
    return { answer: Deferred.await(answer) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { actWhenDrawn };
