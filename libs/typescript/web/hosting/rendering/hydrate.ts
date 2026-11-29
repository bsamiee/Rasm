import { Effect, Schema } from 'effect';
import { hydrateRoot } from 'react-dom/client';
import type { Page } from '#/rendering/page';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hydrate = Effect.fnUntraced(function* <S extends Schema.Codec<unknown, unknown>>(page: Page<S>) {
    const { textContent } = yield* Effect.fromNullishOr(document.getElementById(page.data.id));
    hydrateRoot(document, page.document(yield* Schema.decodeEffect(page.data.json)(textContent), textContent, { lang: document.documentElement.lang }));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hydrate };
