import '@rasm/web-media/view/bitmap-canvas.css';
import '@rasm/web-media/view/picture.css';
import '@rasm/web-media/view/lightbox.css';
import { assert, describe, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { assertValidHtml } from '@rasm/testing/web/html';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Rendition } from '@rasm/web-media/rendition';
import { Alt } from '@rasm/web-media/view/alt';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { Gallery } from '@rasm/web-media/view/gallery';
import { Lightbox } from '@rasm/web-media/view/lightbox';
import { Picture } from '@rasm/web-media/view/picture';
import { ByteSize, Effect, Option, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlServer } from 'effect/ui/html';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOCUMENT_SHELL = '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Media Browser Suite</title></head><body><!--app-html--></body></html>';

const SSR_PNG_DATA_URL = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2dIAAAAASUVORK5CYII=';

// --- [MODELS] --------------------------------------------------------------------------

const LightboxMessage = UiSchema.TaggedEnum({ Moved: { index: Schema.Int }, Closed: {} });

const LightboxHost = Html.component({
    name: 'LightboxHost',
    props: Schema.Struct({ items: Schema.NonEmptyArray(Picture.Still) }),
    model: Schema.Struct({ index: Schema.Int, open: Schema.Boolean }),
    message: LightboxMessage,
}).make({
    init: () => ({ index: 0, open: true }),
    update: {
        Moved: ($, { index }) => $.evolve({ index }),
        Closed: ($) => $.evolve({ open: false }),
    },
    view: (h, model) =>
        Lightbox(h, {
            props: { items: h.props.items, index: model.index, open: model.open, label: 'Project gallery' },
            onEmit: { Moved: ({ index }) => LightboxMessage.Moved({ index }), Closed: () => LightboxMessage.Closed() },
        }),
});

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

const decodePixel = (blob: Blob, { x, y }: { readonly x: number; readonly y: number }) =>
    Effect.scoped(
        Effect.gen(function* () {
            const bitmap = yield* Encoder.decode(blob, 'sample');
            const surface = yield* Encoder.Surface.make({ colorSpace: 'srgb', subject: 'sample' });
            const rgba = yield* surface.render(bitmap.width, bitmap.height, (_canvas, context) =>
                Effect.sync(() => {
                    context.drawImage(bitmap, 0, 0);
                    const [r = 0, g = 0, b = 0, a = 0] = context.getImageData(x, y, 1, 1).data;
                    return [r, g, b, a] as const;
                }),
            );
            return { width: bitmap.width, height: bitmap.height, rgba };
        }),
    );

const blobToDataUrl = (blob: Blob) => Effect.promise(() => blob.arrayBuffer()).pipe(Effect.map((buffer) => `data:${blob.type};base64,${encodeBase64(new Uint8Array(buffer))}`));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('encoder', () => {
    it.live(
        'encodes cropped WebP and display-p3 PNG and probes PNG in a scoped worker',
        Effect.fnUntraced(function* () {
            const formats = yield* Encoder.formats;
            assert.isTrue(formats.has('image/webp'));
            assert.isTrue(formats.has('image/png'));

            const sourceCanvas = yield* paintSplitCanvas({ width: 1600, height: 1200, topColor: 'rgb(220, 20, 40)', bottomColor: 'rgb(20, 80, 220)' });
            const srgbSurface = yield* Encoder.Surface.make({ colorSpace: 'srgb', subject: 'srgb-surface' });
            const p3Surface = yield* Encoder.Surface.make({ colorSpace: 'display-p3', subject: 'p3-surface' });
            assert.strictEqual(srgbSurface.colorSpace, 'srgb');
            assert.strictEqual(p3Surface.colorSpace, 'display-p3');

            const croppedWebp = yield* Encoder.transcode(sourceCanvas, {
                width: 320,
                mime: 'image/webp',
                quality: 0.9,
                colorSpace: 'srgb',
                surface: srgbSurface,
                crop: { aspect: 1.6, focus: Rendition.Focus.make({ x: 0.5, y: 0 }) },
                subject: 'cropped.webp',
            });
            const webpBytes = new Uint8Array(yield* Effect.promise(() => croppedWebp.blob.arrayBuffer()));
            const webpHeader = new TextDecoder().decode(webpBytes.subarray(0, 12));
            assert.strictEqual(croppedWebp.rendition.width, 320);
            assert.strictEqual(croppedWebp.rendition.height, 200);
            assert.strictEqual(croppedWebp.rendition.mime, 'image/webp');
            assert.strictEqual(ByteSize.toUnit(croppedWebp.rendition.size, 'B'), croppedWebp.blob.size);
            assert.isTrue(webpHeader.startsWith('RIFF') && webpHeader.endsWith('WEBP'));

            const topSample = yield* decodePixel(croppedWebp.blob, { x: 160, y: 40 });
            const [topRed, , topBlue] = topSample.rgba;
            assert.strictEqual(topSample.width, 320);
            assert.strictEqual(topSample.height, 200);
            assert.isAbove(topRed, 180);
            assert.isBelow(topBlue, 80);

            const ingest = yield* IngestWorker.make;
            const png = yield* Effect.promise(() => sourceCanvas.convertToBlob());
            const ingested = yield* ingest.probe(new File([png], 'drawing.png', { type: png.type }), {
                ladder: Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 160, maximum: 160 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/webp', quality: 0.9 }] }),
                concurrency: 1,
                buckets: 1,
            });
            assert.include(ingested.asset, { kind: 'image', mime: 'image/png', width: 1600, height: 1200 });
            assert.deepStrictEqual(
                ingested.encoded.map(({ rendition }) => [rendition.width, rendition.height, rendition.mime]),
                [[160, 120, 'image/webp']],
            );

            const p3Png = yield* Encoder.transcode(sourceCanvas, {
                width: 160,
                mime: 'image/png',
                colorSpace: 'display-p3',
                surface: p3Surface,
                subject: 'wide.png',
            });
            const pngBytes = new Uint8Array(yield* Effect.promise(() => p3Png.blob.arrayBuffer()));
            assert.deepStrictEqual([...pngBytes.subarray(0, 4)], [0x89, 0x50, 0x4e, 0x47]);
            assert.strictEqual(p3Png.rendition.width, 160);
            assert.strictEqual(p3Png.rendition.height, 120);

            const bottomSample = yield* decodePixel(p3Png.blob, { x: 80, y: 100 });
            const [bottomRed, , bottomBlue] = bottomSample.rgba;
            assert.strictEqual(bottomSample.width, 160);
            assert.strictEqual(bottomSample.height, 120);
            assert.isBelow(bottomRed, 80);
            assert.isAbove(bottomBlue, 180);

            const mismatch = yield* Effect.flip(
                Encoder.transcode(sourceCanvas, {
                    width: 160,
                    mime: 'image/png',
                    colorSpace: 'srgb',
                    surface: p3Surface,
                    subject: 'mismatch.png',
                }),
            );
            assert.deepStrictEqual(mismatch.reason, { _tag: 'Unsupported' });
        }, Effect.scoped),
    );
});

describe('bitmap canvas, picture, and lightbox', () => {
    it.live(
        'mounts BitmapCanvas with zero object URLs and passes axe-core',
        Effect.fnUntraced(function* () {
            using createObjectUrl = vi.spyOn(URL, 'createObjectURL');
            const sourceCanvas = yield* paintSplitCanvas({ width: 320, height: 200, topColor: 'rgb(30, 140, 90)', bottomColor: 'rgb(20, 60, 180)' });
            const encoded = yield* Encoder.transcode(sourceCanvas, { width: 160, mime: 'image/webp', quality: 0.9, colorSpace: 'srgb', subject: 'preview.webp' });
            const buffer = yield* Effect.promise(() => encoded.blob.arrayBuffer());

            const container = yield* createMainContainer;
            const root = yield* BrowserHost.mountEffect(BitmapCanvas, { source: encoded.blob, subject: 'tab-preview', alt: Alt.cases.Described.make({ text: 'Tab preview' }) }, container, { head: false });

            yield* Effect.promise(() => expect.poll(() => container.querySelector('canvas[data-bitmap-canvas][data-status="loaded"]') !== null).toBe(true));
            const canvas = yield* Effect.fromOption(Option.fromNullishOr(container.querySelector('canvas[data-bitmap-canvas]')).pipe(Option.filter((node): node is HTMLCanvasElement => node instanceof HTMLCanvasElement)));
            assert.strictEqual(canvas.width, 160);
            assert.strictEqual(canvas.height, 100);
            assert.strictEqual(canvas.getAttribute('role'), 'img');
            assert.strictEqual(canvas.getAttribute('aria-label'), 'Tab preview');
            assert.strictEqual(createObjectUrl.mock.calls.length, 0);
            assert.notInclude(container.innerHTML, 'blob:');
            yield* Accessibility.assert(container);

            yield* Effect.sync(() => {
                root.setProps({ source: buffer, subject: 'tab-preview-buffer', alt: Alt.cases.Decorative.make({}) });
            });
            yield* Effect.promise(() => expect.poll(() => canvas.dataset['status'] === 'loaded' && canvas.getAttribute('aria-hidden') === 'true').toBe(true));
            assert.strictEqual(createObjectUrl.mock.calls.length, 0);
            yield* Accessibility.assert(container);
        }, Effect.scoped),
    );

    it.live(
        'renders Picture and Lightbox with Stage keyboard nav',
        Effect.fnUntraced(function* () {
            yield* Effect.promise(() => page.viewport(1024, 720));
            const firstCanvas = yield* paintSplitCanvas({ width: 240, height: 160, topColor: 'rgb(200, 60, 40)', bottomColor: 'rgb(40, 90, 180)' });
            const secondCanvas = yield* paintSplitCanvas({ width: 240, height: 160, topColor: 'rgb(40, 150, 110)', bottomColor: 'rgb(160, 120, 30)' });
            const [firstEncoded, secondEncoded] = yield* Effect.all([Encoder.transcode(firstCanvas, { width: 240, mime: 'image/png', colorSpace: 'srgb', subject: 'courtyard.png' }), Encoder.transcode(secondCanvas, { width: 240, mime: 'image/png', colorSpace: 'srgb', subject: 'elevation.png' })]);
            const [firstUrl, secondUrl] = yield* Effect.all([blobToDataUrl(firstEncoded.blob), blobToDataUrl(secondEncoded.blob)]);

            const firstStill = Picture.Still.make({
                image: { mime: 'image/png', width: 240, height: 160, color: '#011c30' },
                src: firstUrl,
                sources: [{ mime: 'image/png', width: 240, src: firstUrl }],
                alt: Alt.cases.Described.make({ text: 'Courtyard facade' }),
            });
            const secondStill = Picture.Still.make({
                image: { mime: 'image/png', width: 240, height: 160, color: '#103020' },
                src: secondUrl,
                sources: [{ mime: 'image/png', width: 240, src: secondUrl }],
                alt: Alt.cases.Described.make({ text: 'South elevation' }),
            });

            const pictureContainer = yield* createMainContainer;
            yield* BrowserHost.mountEffect(Picture, { ...firstStill, sizes: '240px', priority: 'visible' }, pictureContainer, { head: false });
            yield* Effect.promise(() => expect.poll(() => pictureContainer.querySelector('picture[data-media-picture][data-status="loaded"]') !== null).toBe(true));
            const img = yield* Effect.fromOption(Option.fromNullishOr(pictureContainer.querySelector('img')).pipe(Option.filter((node): node is HTMLImageElement => node instanceof HTMLImageElement)));
            assert.strictEqual(img.naturalWidth, 240);
            assert.strictEqual(img.naturalHeight, 160);
            yield* Accessibility.assert(pictureContainer);

            const renderedPicture = yield* HtmlServer.renderToHtml(Picture, { ...firstStill, sizes: '240px', priority: 'visible' });
            yield* assertValidHtml(HtmlServer.document(DOCUMENT_SHELL, renderedPicture));

            const lightboxContainer = yield* createMainContainer;
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    const sheet = document.createElement('style');
                    sheet.textContent = '[data-media-lightbox] { inline-size: 800px; block-size: 520px; }';
                    document.head.append(sheet);
                    return sheet;
                }),
                (sheet) =>
                    Effect.sync(() => {
                        sheet.remove();
                    }),
            );
            yield* BrowserHost.mountEffect(LightboxHost, { items: [firstStill, secondStill] }, lightboxContainer, { head: false });
            yield* Effect.promise(() => expect.element(page.getByRole('dialog', { name: 'Project gallery' })).toBeVisible());
            yield* Effect.promise(() => expect.element(page.getByRole('listbox', { name: 'Filmstrip' })).toBeVisible());
            yield* Accessibility.assert(lightboxContainer);

            const stage = yield* Effect.fromOption(Option.fromNullishOr(lightboxContainer.querySelector('[data-media-lightbox-stage]')).pipe(Option.filter((node): node is HTMLElement => node instanceof HTMLElement)));
            yield* Effect.sync(() => {
                stage.focus();
            });
            yield* Effect.promise(() => userEvent.keyboard('{ArrowRight}'));
            yield* Effect.promise(() => expect.poll(() => lightboxContainer.querySelector('[role="status"]')?.textContent).toBe('2 of 2'));

            yield* Effect.promise(() => userEvent.click(page.getByRole('option', { name: 'Courtyard facade' })));
            yield* Effect.promise(() => expect.poll(() => lightboxContainer.querySelector('[role="status"]')?.textContent).toBe('1 of 2'));

            const renderedCanvas = yield* HtmlServer.renderToHtml(BitmapCanvas, { source: firstEncoded.blob, subject: 'canvas-ssr', alt: Alt.cases.Described.make({ text: 'Courtyard preview' }) });
            yield* assertValidHtml(HtmlServer.document(DOCUMENT_SHELL, renderedCanvas));
        }, Effect.scoped),
    );

    it.effect(
        'hydrates Picture and Gallery via Ssr.ssr in Chromium',
        Effect.fnUntraced(
            function* () {
                const still = {
                    image: { mime: 'image/png' as const, width: 240, height: 160 },
                    src: SSR_PNG_DATA_URL,
                    sources: [{ mime: 'image/png' as const, width: 240, src: SSR_PNG_DATA_URL }],
                    alt: { _tag: 'Described' as const, text: 'Courtyard facade' },
                };
                const pictureSsr = yield* Ssr.ssr(Picture, { ...still, sizes: '240px', priority: 'visible' });
                const gallerySsr = yield* Ssr.ssr(Gallery, { items: [still], label: 'Project images', row: '160px', index: 0 });
                assert.include(pictureSsr.adopted, '/MediaPicture');
                assert.include(gallerySsr.adopted, '/MediaGallery');
            },
            Effect.scoped,
            Effect.provide(TestHost.layer()),
        ),
    );
});
