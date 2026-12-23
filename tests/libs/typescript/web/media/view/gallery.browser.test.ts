import { assert, it } from '@effect/vitest';
import { Alt } from '@rasm/web-media/view/alt';
import { Gallery } from '@rasm/web-media/view/gallery';
import { Effect } from 'effect';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'hydrates server-rendered tiles without replacing them',
    Effect.fnUntraced(function* () {
        const { adopted } = yield* Ssr.ssr(Gallery, { items: [{ image: { mime: 'image/jpeg', width: 240, height: 160 }, src: 'data:,', sources: [], alt: Alt.cases.Described.make({ text: 'Courtyard facade' }) }], label: 'Project images', row: '160px', index: 0 });

        assert.include(adopted, '/MediaGallery');
    }, Effect.provide(TestHost.layer())),
);
