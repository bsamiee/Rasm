import '@rasm/web-media/view/picture.css';
import '@rasm/web-media/view/lightbox.css';
import { expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { Alt } from '@rasm/web-media/view/alt';
import { Lightbox } from '@rasm/web-media/view/lightbox';
import { Picture } from '@rasm/web-media/view/picture';
import { Effect, Option, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { page, userEvent } from 'vitest/browser';

// --- [MODELS] --------------------------------------------------------------------------

const LightboxMessage = UiSchema.TaggedEnum({ Moved: { index: Schema.Int }, Closed: {} });

const LightboxHost = Html.component({ name: 'LightboxHost', props: Schema.Struct({ items: Schema.NonEmptyArray(Picture.Still) }), model: Schema.Struct({ index: Schema.Int, open: Schema.Boolean }), message: LightboxMessage }).make({
    init: () => ({ index: 0, open: true }),
    update: { Moved: ($, { index }) => $.evolve({ index }), Closed: ($) => $.evolve({ open: false }) },
    view: (h, model) => Lightbox(h, { props: { items: h.props.items, index: model.index, open: model.open, label: 'Project gallery' }, onEmit: { Moved: ({ index }) => LightboxMessage.Moved({ index }), Closed: () => LightboxMessage.Closed() } }),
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

const blobToDataUrl = (blob: Blob) => Effect.promise(() => blob.arrayBuffer()).pipe(Effect.map((buffer) => `data:${blob.type};base64,${encodeBase64(new Uint8Array(buffer))}`));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.live(
    'renders Lightbox with Stage keyboard nav and passes axe-core',
    Effect.fnUntraced(function* () {
        yield* Effect.promise(() => page.viewport(1024, 720));
        const firstCanvas = yield* paintSplitCanvas({ width: 240, height: 160, topColor: 'rgb(200, 60, 40)', bottomColor: 'rgb(40, 90, 180)' });
        const secondCanvas = yield* paintSplitCanvas({ width: 240, height: 160, topColor: 'rgb(40, 150, 110)', bottomColor: 'rgb(160, 120, 30)' });
        const [firstEncoded, secondEncoded] = yield* Effect.all([Encoder.transcode(firstCanvas, { width: 240, mime: 'image/png', colorSpace: 'srgb', subject: 'courtyard.png' }), Encoder.transcode(secondCanvas, { width: 240, mime: 'image/png', colorSpace: 'srgb', subject: 'elevation.png' })]);
        const [firstUrl, secondUrl] = yield* Effect.all([blobToDataUrl(firstEncoded.blob), blobToDataUrl(secondEncoded.blob)]);

        const firstStill = Picture.Still.make({ image: { mime: 'image/png', width: 240, height: 160, color: '#011c30' }, src: firstUrl, sources: [{ mime: 'image/png', width: 240, src: firstUrl }], alt: Alt.cases.Described.make({ text: 'Courtyard facade' }) });
        const secondStill = Picture.Still.make({ image: { mime: 'image/png', width: 240, height: 160, color: '#103020' }, src: secondUrl, sources: [{ mime: 'image/png', width: 240, src: secondUrl }], alt: Alt.cases.Described.make({ text: 'South elevation' }) });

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
    }, Effect.scoped),
);
