import '@rasm/web-media/view/bitmap-canvas.css';
import { assert, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { Encoder } from '@rasm/web-media/ingest/encoder';
import { Alt } from '@rasm/web-media/view/alt';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { Effect, Option } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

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
