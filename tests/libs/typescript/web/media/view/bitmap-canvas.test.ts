import { it } from '@effect/vitest';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { Alt } from '@rasm/web-media/view/alt';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { Deferred, Effect, Exit, Layer } from 'effect';
import { Renderer } from 'effect/ui';
import { HtmlServer } from 'effect/ui/html';
import { HtmlLocator, HtmlScene, TestHtmlHost } from 'effect/ui/html/testing';
import { Locator, Story, TestHost } from 'effect/ui/testing';
import { expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const canvasHost = (context: { readonly transferFromImageBitmap: (bitmap: ImageBitmap | null) => void } | null) => {
    const base = TestHost.makeHost();
    const canvases = vi.fn<(node: TestHost.TestNode & { width: number; height: number }) => TestHost.TestNode>((node) => node);
    const getContext = vi.fn<(id: string) => typeof context>((id) => (id === 'bitmaprenderer' ? context : null));
    const host: Renderer.Host<TestHost.TestNode> = {
        ...base,
        runsMounts: true,
        createElement: (tag, props, parent) => {
            const node = base.createElement(tag, props, parent);
            return tag === 'canvas' ? canvases(Object.assign(node, { width: 0, height: 0, getContext })) : node;
        },
    };
    return { host, container: host.createElement('div', {}), canvases, getContext };
};

const awaitStatus = (root: Renderer.Root<{ readonly status: string }, never, never>, expected: string): Effect.Effect<{ readonly status: string } | undefined> =>
    Effect.suspend(() => {
        const current = root.model();
        return current?.status === expected ? Effect.succeed(current) : Effect.yieldNow.pipe(Effect.andThen(awaitStatus(root, expected)));
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

it('renders BitmapCanvas with Alt semantics, status transitions, and no inline object-fit override', () => {
    const first = new Blob([new Uint8Array([1, 2, 3])], { type: 'image/webp' });
    const second = new ArrayBuffer(4);
    const describedAlt = Alt.cases.Described.make({ text: 'Preview of tab' });
    const decorativeAlt = Alt.cases.Decorative.make({});
    const described = HtmlScene.start(BitmapCanvas, { source: first, subject: 'tab-1', alt: describedAlt });
    described.expect(HtmlLocator.role('img', { name: 'Preview of tab' })).toHaveAttributes({ 'data-bitmap-canvas': '', 'data-status': 'pending', 'aria-hidden': false, style: false });

    expect(described.get(Locator.tag('canvas'))).toMatchObject({ mount: { name: 'BitmapCanvasRendering', args: { source: first, subject: 'tab-1' } } });

    const decorative = HtmlScene.start(BitmapCanvas, { source: second, subject: 'tab-2', alt: decorativeAlt });
    decorative.expect(Locator.tag('canvas')).toHaveAttributes({ 'data-bitmap-canvas': '', 'data-status': 'pending', 'aria-hidden': 'true', role: false, 'aria-label': false });

    const story = Story.start(BitmapCanvas, { source: first, subject: 'tab-1', alt: describedAlt }).send({ _tag: 'Loaded' });

    expect(story.current.model).toStrictEqual({ status: 'loaded' });

    story.props({ source: first, subject: 'tab-1', alt: decorativeAlt });

    expect(story.current.model).toStrictEqual({ status: 'loaded' });

    story.props({ source: second, subject: 'tab-2', alt: decorativeAlt });

    expect(story.current.model).toStrictEqual({ status: 'pending' });

    story.send({ _tag: 'FailedLoad' });

    expect(story.current.model).toStrictEqual({ status: 'failed' });
});

it.live('runs BitmapCanvasRendering on bitmaprenderer, cancels stale decodes via switchMap, closes bitmaps, and clears on failure and unmount', () => {
    const firstGate = Promise.withResolvers<ImageBitmap>();
    const secondGate = Promise.withResolvers<ImageBitmap>();
    const firstClose = vi.fn<() => void>();
    const secondClose = vi.fn<() => void>();
    const thirdClose = vi.fn<() => void>();
    const firstBitmap = { width: 120, height: 80, close: firstClose };
    const secondBitmap = { width: 320, height: 200, close: secondClose };
    const thirdBitmap = { width: 64, height: 64, close: thirdClose };
    const firstSource = new Blob([new Uint8Array([1])], { type: 'image/webp' });
    const secondSource = new ArrayBuffer(4);
    const brokenSource = new Blob([new Uint8Array([9])], { type: 'image/webp' });
    const transferFailSource = new Blob([new Uint8Array([7])], { type: 'image/webp' });
    const transferred = vi.fn<(bitmap: ImageBitmap | null) => void>();
    const responses = new Map<ImageBitmapSource, Promise<ImageBitmap>>([
        [firstSource, firstGate.promise],
        [transferFailSource, Promise.resolve(Object.assign(thirdBitmap, {}))],
    ]);
    const firstDecodeStarted = Deferred.makeUnsafe<void>();
    const secondDecodeStarted = Deferred.makeUnsafe<void>();
    const decodeCalls = new Set<number>();
    const decode = vi.fn<(source: ImageBitmapSource) => Promise<ImageBitmap>>((source) => {
        const index = decodeCalls.size;
        decodeCalls.add(index);
        [firstDecodeStarted, secondDecodeStarted].slice(index, index + 1).forEach((started) => {
            Deferred.doneUnsafe(started, Exit.void);
        });
        return responses.get(source) ?? secondGate.promise;
    });
    vi.stubGlobal('createImageBitmap', decode);
    const alt = Alt.cases.Decorative.make({});
    return Effect.gen(function* () {
        const { host, container, canvases, getContext } = canvasHost({ transferFromImageBitmap: transferred });
        const models = yield* Effect.scoped(
            Effect.gen(function* () {
                const root = yield* Renderer.mount(BitmapCanvas, { source: firstSource, subject: 'tab-1', alt }, container);
                yield* Deferred.await(firstDecodeStarted);
                root.setProps({ source: secondSource, subject: 'tab-2', alt });
                yield* Effect.yieldNow;
                firstGate.resolve(Object.assign(firstBitmap, {}));
                yield* Deferred.await(secondDecodeStarted);
                secondGate.resolve(Object.assign(secondBitmap, {}));
                const loaded = yield* awaitStatus(root, 'loaded');
                decode.mockRejectedValueOnce(new Error('corrupt'));
                root.setProps({ source: brokenSource, subject: 'tab-3', alt });
                const failed = yield* awaitStatus(root, 'failed');
                transferred.mockImplementationOnce(() => {
                    throw new Error('detached');
                });
                root.setProps({ source: transferFailSource, subject: 'tab-4', alt });
                const transferFailed = yield* awaitStatus(root, 'failed');
                return { loaded, failed, transferFailed };
            }),
        ).pipe(Effect.provide(Layer.merge(Renderer.layer(host), TestHtmlHost.layer())));
        const unsupported = canvasHost(null);
        const unsupportedModel = yield* Effect.scoped(
            Effect.gen(function* () {
                const root = yield* Renderer.mount(BitmapCanvas, { source: firstSource, subject: 'tab-5', alt }, unsupported.container);
                return yield* awaitStatus(root, 'failed');
            }),
        ).pipe(Effect.provide(Layer.merge(Renderer.layer(unsupported.host), TestHtmlHost.layer())));
        const canvas = canvases.mock.calls[0]?.[0];

        expect(getContext).toHaveBeenCalledWith('bitmaprenderer');
        expect({ models, unsupportedModel, size: [canvas?.width, canvas?.height] }).toStrictEqual({ models: { loaded: { status: 'loaded' }, failed: { status: 'failed' }, transferFailed: { status: 'failed' } }, unsupportedModel: { status: 'failed' }, size: [64, 64] });
        expect(transferred.mock.calls).toStrictEqual([[secondBitmap], [null], [thirdBitmap], [null], [null]]);
        expect({ firstClosed: firstClose.mock.calls.length, secondClosed: secondClose.mock.calls.length, thirdClosed: thirdClose.mock.calls.length }).toStrictEqual({ firstClosed: 1, secondClosed: 1, thirdClosed: 1 });
    });
});

it.live(
    'server-renders BitmapCanvas into a valid HTML document',
    Effect.fnUntraced(function* () {
        const renderedCanvas = yield* HtmlServer.renderToHtml(BitmapCanvas, { source: new Blob([new Uint8Array([1])], { type: 'image/webp' }), subject: 'thumb', alt: Alt.cases.Described.make({ text: 'Preview' }) });
        yield* validateHtml(HtmlServer.document('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Canvas</title></head><body><!--app-html--></body></html>', renderedCanvas));
    }, Effect.provide(TestHost.layer())),
);
