import { Effect } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const samplePicture = Effect.fnUntraced(function* (width: number, height: number, fills: readonly (readonly [fill: string, x: number, y: number])[], settings?: CanvasRenderingContext2DSettings) {
    const context = yield* Effect.fromNullishOr(new OffscreenCanvas(width, height).getContext('2d', settings));
    fills.forEach(([fillStyle, x, y]) => Object.assign(context, { fillStyle }).fillRect(x, y, width, height));
    const { canvas } = context;
    const blob = yield* Effect.promise(() => canvas.convertToBlob());
    return { canvas, file: new File([blob], 'picture.png', { type: blob.type }) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { samplePicture };
