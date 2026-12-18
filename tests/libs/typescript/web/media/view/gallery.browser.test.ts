import { assert, it } from '@effect/vitest';
import { Gallery } from '@rasm/web-media/view/gallery';
import { Effect } from 'effect';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SSR_PNG_DATA_URL = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'hydrates Gallery via Ssr.ssr in Chromium',
    Effect.fnUntraced(
        function* () {
            const still = { image: { mime: 'image/png' as const, width: 240, height: 160 }, src: SSR_PNG_DATA_URL, sources: [{ mime: 'image/png' as const, width: 240, src: SSR_PNG_DATA_URL }], alt: { _tag: 'Described' as const, text: 'Courtyard facade' } };
            const gallerySsr = yield* Ssr.ssr(Gallery, { items: [still], label: 'Project images', row: '160px', index: 0 });
            assert.include(gallerySsr.adopted, '/MediaGallery');
        },
        Effect.scoped,
        Effect.provide(TestHost.layer()),
    ),
);
