import '@rasm/web-media/view/picture.css';
import { assert, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { Alt } from '@rasm/web-media/view/alt';
import { Picture } from '@rasm/web-media/view/picture';
import { Effect, Option, Schema } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { page } from 'vitest/browser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SSR_PNG_DATA_URL = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeBase64 = Schema.encodeSync(Schema.Uint8ArrayFromBase64);

const createMainContainer = Effect.acquireRelease(
    Effect.sync(() => {
        const main = document.createElement('main');
        document.body.append(main);
        return main;
    }),
    (main) =>
        Effect.sync(() => {
            main.remove();
        }),
);

const paintSplitCanvas = Effect.fnUntraced(function* ({ width, height, topColor, bottomColor }: { readonly width: number; readonly height: number; readonly topColor: string; readonly bottomColor: string }) {
    const canvas = new OffscreenCanvas(width, height);
    const context = yield* Effect.fromNullishOr(canvas.getContext('2d', { colorSpace: 'srgb' }));
    context.fillStyle = topColor;
    context.fillRect(0, 0, width, Math.floor(height / 2));
    context.fillStyle = bottomColor;
    context.fillRect(0, Math.floor(height / 2), width, height - Math.floor(height / 2));
    return canvas;
});

const blobToDataUrl = (blob: Blob) => Effect.promise(() => blob.arrayBuffer()).pipe(Effect.map((buffer) => `data:${blob.type};base64,${encodeBase64(new Uint8Array(buffer))}`));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'renders Picture with natural dimensions and passes axe-core',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(1024, 720));
        const firstCanvas = yield* paintSplitCanvas({ width: 240, height: 160, topColor: 'rgb(200, 60, 40)', bottomColor: 'rgb(40, 90, 180)' });
        const firstEncoded = yield* Encoder.transcode(firstCanvas, { width: 240, mime: 'image/png', colorSpace: 'srgb', subject: 'courtyard.png' });
        const firstUrl = yield* blobToDataUrl(firstEncoded.blob);
        const firstStill = Picture.Still.make({ image: { mime: 'image/png', width: 240, height: 160, color: '#011c30' }, src: firstUrl, sources: [{ mime: 'image/png', width: 240, src: firstUrl }], alt: Alt.cases.Described.make({ text: 'Courtyard facade' }) });

        const pictureContainer = yield* createMainContainer;
        yield* BrowserHost.mountEffect(Picture, { ...firstStill, sizes: '240px', priority: 'visible' }, pictureContainer, { head: false });
        yield* Effect.promise(() => expect.poll(() => pictureContainer.querySelector('picture[data-media-picture][data-status="loaded"]') !== null).toBe(true));
        const img = yield* Effect.fromOption(Option.fromNullishOr(pictureContainer.querySelector('img')).pipe(Option.filter((node): node is HTMLImageElement => node instanceof HTMLImageElement)));
        assert.strictEqual(img.naturalWidth, 240);
        assert.strictEqual(img.naturalHeight, 160);
        yield* Accessibility.assert(pictureContainer);
    }, Effect.scoped),
);

it.effect(
    'hydrates Picture via Ssr.ssr in Chromium',
    Effect.fnUntraced(
        function* () {
            const still = { image: { mime: 'image/png' as const, width: 240, height: 160 }, src: SSR_PNG_DATA_URL, sources: [{ mime: 'image/png' as const, width: 240, src: SSR_PNG_DATA_URL }], alt: { _tag: 'Described' as const, text: 'Courtyard facade' } };
            const pictureSsr = yield* Ssr.ssr(Picture, { ...still, sizes: '240px', priority: 'visible' });
            assert.include(pictureSsr.adopted, '/MediaPicture');
        },
        Effect.scoped,
        Effect.provide(TestHost.layer()),
    ),
);
