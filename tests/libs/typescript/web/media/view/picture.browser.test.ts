import '@rasm/web-media/view/picture.css';
import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Alt } from '@rasm/web-media/view/alt';
import { Picture } from '@rasm/web-media/view/picture';
import { Effect } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { page } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const src = `data:image/svg+xml,${encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="240" height="160"><rect width="240" height="160" fill="teal"/></svg>')}`;
const props = { image: { mime: 'image/svg+xml', width: 240, height: 160 }, src, sources: [{ mime: 'image/svg+xml', width: 240, src }], alt: Alt.cases.Described.make({ text: 'Courtyard facade' }), sizes: '240px', priority: 'visible' } as const;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'loads its image at natural dimensions and passes axe-core',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Picture, props, container, { head: false });
        yield* Effect.promise(() => expect.poll(() => container.querySelector('picture')?.dataset['status']).toBe('loaded'));
        const image = page.getByRole('img', { name: 'Courtyard facade' }).element();
        assert(image instanceof HTMLImageElement);

        assert.deepStrictEqual([image.naturalWidth, image.naturalHeight], [240, 160]);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.effect(
    'offers a retry and the original file when the image cannot be decoded',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        yield* BrowserHost.mountEffect(Picture, { ...props, src: 'data:image/png;base64,AAAA', sources: [] }, container, { head: false });

        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Try again' })).toBeVisible());
        yield* Effect.promise(() => expect.element(page.getByRole('link', { name: 'Open original file' })).toHaveAttribute('href', 'data:image/png;base64,AAAA'));

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.effect(
    'hydrates server-rendered markup without replacing it',
    Effect.fnUntraced(function* () {
        const { adopted } = yield* Ssr.ssr(Picture, props);

        assert.include(adopted, '/MediaPicture');
    }, Effect.provide(TestHost.layer())),
);
