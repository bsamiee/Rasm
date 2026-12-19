import '@rasm/web-media/view/bitmap-canvas.css';
import { assert, expect, it } from '@effect/vitest';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Alt } from '@rasm/web-media/view/alt';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { Effect } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { vi } from 'vitest';
import { page } from 'vitest/browser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const alt = Alt.cases.Described.make({ text: 'Tab preview' });
const canvas = page.getByRole('img', { name: 'Tab preview' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const solidImage = Effect.fnUntraced(function* (width: number, height: number, fill: string) {
    const context = yield* Effect.fromNullishOr(new OffscreenCanvas(width, height).getContext('2d'));
    context.fillStyle = fill;
    context.fillRect(0, 0, width, height);
    return yield* Effect.promise(() => context.canvas.convertToBlob());
});

const shownImage = Effect.gen(function* () {
    const shown = canvas.element();
    assert(shown instanceof HTMLCanvasElement);
    const context = yield* Effect.fromNullishOr(new OffscreenCanvas(shown.width, shown.height).getContext('2d'));
    context.drawImage(shown, 0, 0);
    return { width: shown.width, height: shown.height, rgba: [...context.getImageData(1, 1, 1, 1).data] };
});

const hasStatus = (status: string) => Effect.promise(() => expect.element(canvas).toHaveAttribute('data-status', status));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'paints an image file, then the buffer replacing it, at their own dimensions',
    Effect.fnUntraced(function* () {
        const services = yield* Effect.context<never>();
        const container = yield* attachElement('main');
        const replacement = yield* solidImage(80, 120, 'blue');
        const root = yield* BrowserHost.mountEffect(BitmapCanvas, { source: yield* solidImage(160, 100, 'red'), subject: 'first', alt }, container, { head: false });
        yield* hasStatus('loaded');
        assert.deepStrictEqual(yield* shownImage, { width: 160, height: 100, rgba: [255, 0, 0, 255] });
        yield* Accessibility.assert(container);

        root.setProps({ source: yield* Effect.promise(() => replacement.arrayBuffer()), subject: 'second', alt });
        yield* Effect.promise(() => expect.poll(() => Effect.runPromiseWith(services)(shownImage)).toStrictEqual({ width: 80, height: 120, rgba: [0, 0, 255, 255] }));
    }),
);

it.effect(
    'shows a replacement blob with the same subject and closes the decode it overtook',
    Effect.fnUntraced(function* () {
        const services = yield* Effect.context<never>();
        const container = yield* attachElement('main');
        const overtaken = yield* Effect.flatMap(solidImage(160, 100, 'red'), (blob) => Effect.promise(() => createImageBitmap(blob)));
        const held = Promise.withResolvers<ImageBitmap>();
        using decode = vi.spyOn(globalThis, 'createImageBitmap').mockReturnValueOnce(held.promise);
        const root = yield* BrowserHost.mountEffect(BitmapCanvas, { source: new Blob(), subject: 'first', alt }, container, { head: false });
        yield* Effect.promise(() => expect.poll(() => decode.mock.calls.length).toBe(1));
        root.setProps({ source: yield* solidImage(80, 120, 'blue'), subject: 'first', alt });
        held.resolve(overtaken);

        yield* Effect.promise(() => expect.poll(() => Effect.runPromiseWith(services)(shownImage)).toStrictEqual({ width: 80, height: 120, rgba: [0, 0, 255, 255] }));
        assert.strictEqual(overtaken.width, 0);
    }),
);

it.effect(
    'clears the last image when its replacement cannot be decoded',
    Effect.fnUntraced(function* () {
        const container = yield* attachElement('main');
        const root = yield* BrowserHost.mountEffect(BitmapCanvas, { source: yield* solidImage(160, 100, 'red'), subject: 'first', alt }, container, { head: false });
        yield* hasStatus('loaded');
        root.setProps({ source: new Blob(['no image']), subject: 'broken', alt });
        yield* hasStatus('failed');

        assert.deepStrictEqual((yield* shownImage).rgba, [0, 0, 0, 0]);
    }),
);
