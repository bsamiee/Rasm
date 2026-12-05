import { Cause, Effect, Option, Record, Schema, String } from 'effect';
import { type HydrationOptions, hydrateRoot, type Root } from 'react-dom/client';
import { HostingError } from '#/error';
import type { Page } from '#/rendering/page';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOTS = new WeakMap<Document, Root>();

// --- [MODELS] --------------------------------------------------------------------------

const Direction = Schema.Literals(['ltr', 'rtl', 'auto']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readElementProps = (element: Element | null, omit: ReadonlySet<string>): Record.ReadonlyRecord<string, string> => {
    if (element === null) {
        return {};
    }
    const entries: (readonly [string, string])[] = [];
    for (const { name, value } of element.attributes) {
        if (!omit.has(name)) {
            entries.push([name === 'class' ? 'className' : name, value]);
        }
    }
    return Record.fromEntries(entries);
};
const hydratePage = Effect.fn('hydrate')(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, options?: HydrationOptions) {
    const context = yield* Effect.context<never>();
    const runWithContext = Effect.runSyncWith(context);
    const json = page.schema === Schema.Void ? undefined : yield* Effect.fromOption(Option.fromNullishOr(document.getElementById(page.data.id)?.textContent), () => HostingError.of({ _tag: 'HydrationFailed' }, `Missing #${page.data.id}`)());
    const decoded =
        json === undefined
            ? yield* Schema.decodeEffect(page.schema)(undefined).pipe(Effect.mapError(HostingError.of({ _tag: 'HydrationFailed' }, `Invalid #${page.data.id}`)))
            : yield* Schema.decodeEffect(page.data.json)(json).pipe(Effect.mapError(HostingError.of({ _tag: 'HydrationFailed' }, `Invalid #${page.data.id}`)));
    const langAttr = document.documentElement.getAttribute('lang');
    const dirAttr = document.documentElement.getAttribute('dir');
    const dir = Schema.is(Direction)(dirAttr) ? dirAttr : undefined;
    const element = page.document(decoded, json, {
        ...(langAttr !== null && String.isNonEmpty(langAttr) ? { lang: langAttr } : {}),
        ...(dir === undefined ? {} : { dir }),
        htmlProps: readElementProps(document.documentElement, new Set(['lang', 'dir'])),
        bodyProps: readElementProps(document.body, new Set()),
    });
    const existing = ROOTS.get(document);
    if (existing !== undefined) {
        existing.render(element);
        return existing;
    }
    const hydrationOptions: HydrationOptions = {
        ...options,
        onUncaughtError: (error, errorInfo) => {
            runWithContext(Cause.die(error).pipe(Effect.logError, Effect.annotateLogs({ page: page.name, phase: 'uncaught', componentStack: errorInfo.componentStack ?? '' })));
            options?.onUncaughtError?.(error, errorInfo);
        },
        onCaughtError: (error, errorInfo) => {
            runWithContext(Cause.die(error).pipe(Effect.logWarning, Effect.annotateLogs({ page: page.name, phase: 'caught', componentStack: errorInfo.componentStack ?? '' })));
            options?.onCaughtError?.(error, errorInfo);
        },
        onRecoverableError: (error, errorInfo) => {
            runWithContext(Cause.die(error).pipe(Effect.logWarning, Effect.annotateLogs({ page: page.name, phase: 'recoverable', componentStack: errorInfo.componentStack ?? '' })));
            options?.onRecoverableError?.(error, errorInfo);
        },
    };
    const root = hydrateRoot(document, element, hydrationOptions);
    ROOTS.set(document, root);
    return root;
});
const hydrateScoped = <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, options?: HydrationOptions) =>
    Effect.acquireRelease(hydratePage(page, options), (root) =>
        Effect.sync(() => {
            ROOTS.delete(document);
            root.unmount();
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const hydrate = Object.assign(hydratePage, { scoped: hydrateScoped });

// --- [EXPORTS] -------------------------------------------------------------------------

export { hydrate };
