import { Cause, Effect, Schema, type Scope, String } from 'effect';
import { type HydrationOptions, hydrateRoot, type Root } from 'react-dom/client';
import { Page } from '#/rendering/page';

// --- [TYPES] ---------------------------------------------------------------------------

interface Hydrate {
    <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, options?: HydrationOptions): Effect.Effect<Root, Cause.NoSuchElementError | Schema.SchemaError>;
    readonly scoped: <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, options?: HydrationOptions) => Effect.Effect<Root, Cause.NoSuchElementError | Schema.SchemaError, Scope.Scope>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const HTML_OMIT_ATTRS: ReadonlySet<string> = new Set(['lang', 'dir']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hydratePage = Effect.fn('hydrate')(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, options?: HydrationOptions) {
    const [json, decoded] = yield* page.isVoid
        ? Effect.map(Schema.decodeEffect(page.schema)(undefined), (value) => [undefined, value] as const)
        : Effect.fromNullishOr(document.getElementById(page.data.id)?.textContent).pipe(Effect.flatMap((raw) => Effect.map(Schema.decodeEffect(page.data.json)(raw), (value) => [raw, value] as const)));
    const dirAttr = document.documentElement.getAttribute('dir');
    const normalizedDir = dirAttr === null ? undefined : String.toLowerCase(dirAttr);
    const element = page.document(decoded, json, {
        lang: String.isNonEmpty(document.documentElement.lang) ? document.documentElement.lang : undefined,
        dir: Schema.is(Page.Direction)(normalizedDir) ? normalizedDir : undefined,
        htmlProps: Page.toReactProps(document.documentElement.attributes, HTML_OMIT_ATTRS),
        bodyProps: Page.toReactProps(document.body.attributes),
    });
    const context = yield* Effect.context<never>();
    const runForkWithContext = Effect.runForkWith(context);
    const makeErrorHandler =
        <I extends { readonly componentStack?: string | undefined }>(phase: 'uncaught' | 'caught' | 'recoverable', level: 'Error' | 'Warn', custom: ((error: unknown, errorInfo: I) => void) | undefined, reportDefault: boolean) =>
        (error: unknown, errorInfo: I) => {
            runForkWithContext(
                Cause.die(error).pipe(
                    Effect.logWithLevel(level),
                    Effect.annotateLogs({
                        page: page.name,
                        phase,
                        ...(errorInfo.componentStack !== undefined && String.isNonEmpty(errorInfo.componentStack) ? { componentStack: errorInfo.componentStack } : {}),
                    }),
                ),
            );
            if (custom !== undefined) {
                custom(error, errorInfo);
            } else if (reportDefault) {
                reportError(error);
            }
        };
    return hydrateRoot(document, element, {
        ...options,
        onUncaughtError: makeErrorHandler('uncaught', 'Error', options?.onUncaughtError, true),
        onCaughtError: makeErrorHandler('caught', 'Warn', options?.onCaughtError, false),
        onRecoverableError: makeErrorHandler('recoverable', 'Warn', options?.onRecoverableError, true),
    });
});
const hydrateScoped = Effect.fn('hydrate.scoped')(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, options?: HydrationOptions) {
    return yield* Effect.acquireRelease(hydratePage(page, options), (root) =>
        Effect.sync(() => {
            root.unmount();
        }),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const hydrate: Hydrate = Object.assign(hydratePage, { scoped: hydrateScoped });

// --- [EXPORTS] -------------------------------------------------------------------------

export { hydrate };
