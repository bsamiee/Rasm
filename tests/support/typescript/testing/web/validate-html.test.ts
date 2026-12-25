import { assert, it } from '@effect/vitest';
import { Effect } from 'effect';
import { validateHtml } from '#/web/validate-html';

// --- [OPERATIONS] ----------------------------------------------------------------------

const documentOf = (body: string) => `<!DOCTYPE html><html lang="en"><head><title>Sheets</title></head><body>${body}</body></html>`;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(['', 'plain text', '<!-- a comment -->', '<!DOCTYPE html>', documentOf('<script src="/sheets.js"></script>')])(
    'refuses %j, which draws no element',
    Effect.fnUntraced(function* (html) {
        const { message } = yield* Effect.flip(validateHtml(html));

        assert.include(message, 'Document draws no element');
    }),
);

it.effect.each(['<p>Sheets</p>', documentOf('<main>Sheets</main>')])('accepts %j', (html) => validateHtml(html));
