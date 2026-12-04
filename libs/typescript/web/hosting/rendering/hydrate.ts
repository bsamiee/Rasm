import { Cause, Effect, Schema } from 'effect';
import { type HydrationOptions, hydrateRoot } from 'react-dom/client';
import type { Page } from '#/rendering/page';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hydrate = Effect.fn('hydrate')(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>, options?: HydrationOptions) {
    const textContent = yield* Effect.fromNullishOr(document.getElementById(page.data.id)?.textContent).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`Missing #${page.data.id}`)));
    const decoded = yield* Schema.decodeEffect(page.data.json)(textContent);
    return hydrateRoot(document, page.document(decoded, textContent, { lang: document.documentElement.lang }), options);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hydrate };
