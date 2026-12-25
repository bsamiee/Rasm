import { Array, Effect } from 'effect';
import { page } from 'vitest/browser';

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixelsOf = Effect.fnUntraced(function* (element: Element) {
    const { width, height } = element.getBoundingClientRect();
    const text = yield* Effect.promise(() => page.elementLocator(element).screenshot({ save: false }));
    const picture = Object.assign(new Image(), { src: `data:image/png;base64,${text}` });
    yield* Effect.promise(() => picture.decode());
    const painter = yield* Effect.fromNullishOr(new OffscreenCanvas(width, height).getContext('2d'));
    painter.drawImage(picture, 0, 0, width, height);
    const { data } = painter.getImageData(0, 0, width, height);
    const at = (x: number, y: number): readonly [red: number, green: number, blue: number] => {
        const [red = 0, green = 0, blue = 0] = data.subarray((Math.floor(y) * Math.floor(width) + Math.floor(x)) * 4);
        return [red, green, blue];
    };
    const every = (step: number) => Array.cartesianWith(Array.makeBy(Math.ceil(width / step), Number), Array.makeBy(Math.ceil(height / step), Number), (column, row) => at(column * step, row * step));
    return { width, height, at, every };
}, Effect.orDie);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pixelsOf };
