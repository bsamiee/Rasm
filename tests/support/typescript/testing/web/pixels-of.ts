import { Array, Cause, Effect } from 'effect';
import { page } from 'vitest/browser';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixelsOf = Effect.fnUntraced(function* (element: Element) {
    const { width, height } = element.getBoundingClientRect();
    const { clientWidth, clientHeight } = element.ownerDocument.documentElement;
    yield* Math.min(width, height) >= 1 && width <= clientWidth && height <= clientHeight ? Effect.void : Effect.fail(new Cause.UnknownError(element, `<${element.localName}> of ${width} by ${height} draws nothing, or more than the page of ${clientWidth} by ${clientHeight} holds, which page.viewport sets`));
    const text = yield* Effect.promise(() => page.elementLocator(element).screenshot({ save: false }));
    const picture = Object.assign(new Image(), { src: `data:image/png;base64,${text}` });
    yield* Effect.promise(() => picture.decode());
    const painter = yield* Effect.fromNullishOr(new OffscreenCanvas(width, height).getContext('2d'));
    painter.drawImage(picture, 0, 0, width, height);
    const { data, width: columns } = painter.getImageData(0, 0, width, height);
    const rows = Array.chunksOf(
        Array.chunksOf([...data], 4).map(([red, green = 0, blue = 0]) => [red, green, blue] as const),
        columns,
    );
    return { width, height, at: (x: number, y: number) => Array.getUnsafe(Array.getUnsafe(rows, y), x), sample: (step: number) => Array.chunksOf(rows, step).flatMap(([row]) => Array.chunksOf(row, step).map(([pixel]) => pixel)) };
}, Effect.orDie);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pixelsOf };
