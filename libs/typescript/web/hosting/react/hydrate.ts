import { Cause, Effect, Schema, String } from 'effect';
import { type HydrationOptions, hydrateRoot } from 'react-dom/client';
import { Page } from '#/react/page';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hydratePage = Effect.fn('hydrate')(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, options?: HydrationOptions) {
    const json = page.isVoid ? undefined : yield* Effect.fromNullishOr(document.getElementById(page.data.id)?.textContent);
    const decoded = yield* json === undefined ? Schema.decodeEffect(page.schema)(undefined) : Schema.decodeEffect(page.data.json)(json);
    const element = page.document(decoded, json, Page.documentAttributes(document.documentElement.attributes, document.body.attributes));
    const runForkWithContext = Effect.runForkWith(yield* Effect.context<never>());
    const makeErrorHandler =
        <I extends { readonly componentStack?: string | undefined }>(phase: 'uncaught' | 'caught' | 'recoverable', custom: ((error: unknown, errorInfo: I) => void) | undefined) =>
        (error: unknown, errorInfo: I) => {
            runForkWithContext(
                Cause.die(error).pipe(
                    Effect.logWithLevel(phase === 'uncaught' ? 'Error' : 'Warn'),
                    Effect.annotateLogs({
                        page: page.name,
                        phase,
                        ...(errorInfo.componentStack !== undefined && String.isNonEmpty(errorInfo.componentStack) ? { componentStack: errorInfo.componentStack } : {}),
                    }),
                ),
            );
            if (custom !== undefined) {
                custom(error, errorInfo);
            } else if (phase !== 'caught') {
                reportError(error);
            }
        };
    return hydrateRoot(document, element, {
        ...options,
        onUncaughtError: makeErrorHandler('uncaught', options?.onUncaughtError),
        onCaughtError: makeErrorHandler('caught', options?.onCaughtError),
        onRecoverableError: makeErrorHandler('recoverable', options?.onRecoverableError),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const hydrate = Object.assign(hydratePage, {
    scoped: <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, options?: HydrationOptions) =>
        Effect.acquireRelease(hydratePage(page, options), (root) =>
            Effect.sync(() => {
                root.unmount();
            }),
        ).pipe(Effect.withSpan('hydrate.scoped')),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hydrate };
