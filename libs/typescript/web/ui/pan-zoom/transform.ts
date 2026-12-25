import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import type { RubberBand } from '@rasm/web-motion/rubber-band';
import { Effect, Number, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Size = typeof Box.Size.Type;

interface Range {
    readonly minimum: number;
    readonly maximum: number;
}

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

class PanZoomTransform extends Schema.Class<PanZoomTransform, { readonly brand: unique symbol }>('PanZoomTransform')({
    center: Point.pipe(Schema.withConstructorDefault(Effect.succeed(Point.zero))),
    scale: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    angle: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    isFitted: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
}) {
    static readonly fromAnchor = (point: Point, offset: Point, { scale, angle }: { readonly scale: number; readonly angle: number }): PanZoomTransform => PanZoomTransform.make({ center: Point.subtract(point, rotate(offset, -angle, 1 / scale)), scale, angle: normalizeAngle(angle) });

    static readonly fit = (content: Box, viewport: Size, { angle = 0, margin = 0, maximum = 1 }: { readonly angle?: number | undefined; readonly margin?: number | undefined; readonly maximum?: number | undefined } = {}): PanZoomTransform => {
        const { width, height } = content.transform(Transform.rotate(angle));
        const scale = Math.min((viewport.width - 2 * margin) / width, (viewport.height - 2 * margin) / height, maximum);
        return PanZoomTransform.make({ center: content.center, scale: scale > 0 ? scale : maximum, angle, isFitted: true });
    };

    // --- [COORDINATES]

    toMatrix({ width, height }: Size): Transform {
        return Transform.translate(Point.scale(this.center, -1))
            .compose(Transform.rotate(this.angle))
            .compose(Transform.scale(this.scale))
            .compose(Transform.translate(Point.of(width / 2, height / 2)));
    }
    toPlane(offset: Point): Point {
        return Point.add(this.center, rotate(offset, -this.angle, 1 / this.scale));
    }
    toOffset(point: Point): Point {
        return rotate(Point.subtract(point, this.center), this.angle, this.scale);
    }
    visibleBounds(viewport: Size, margin = 0): Box {
        return Box.around(Point.zero, viewport.width + 2 * margin, viewport.height + 2 * margin).transform(
            Transform.scale(1 / this.scale)
                .compose(Transform.rotate(-this.angle))
                .compose(Transform.translate(this.center)),
        );
    }
    interval({ spacing, minimum }: { readonly spacing: number; readonly minimum: number }): number {
        return spacing * 2 ** Math.max(0, Math.ceil(Math.log2(minimum / (spacing * this.scale))));
    }

    // --- [MOVEMENT]

    pan(delta: Point): PanZoomTransform {
        return delta.x === 0 && delta.y === 0 ? this : PanZoomTransform.make({ ...this, center: Point.subtract(this.center, rotate(delta, -this.angle, 1 / this.scale)), isFitted: false });
    }
    zoom(scale: number, { origin = Point.zero, angle = this.angle }: { readonly origin?: Point | undefined; readonly angle?: number | undefined } = {}): PanZoomTransform {
        return scale === this.scale && angle === this.angle ? this : PanZoomTransform.fromAnchor(this.toPlane(origin), origin, { scale, angle });
    }
    reveal(box: Box, viewport: Size, margin = 0): PanZoomTransform {
        const shift = (start: number, end: number, length: number) => (start < margin ? margin - start : Number.clamp(length - margin - end, { minimum: margin - start, maximum: 0 }));
        return this.pan(Point.of(shift(box.minX, box.maxX, viewport.width), shift(box.minY, box.maxY, viewport.height)));
    }
    interpolate(target: PanZoomTransform, progress: number): PanZoomTransform {
        const scale = this.scale * (target.scale / this.scale) ** progress;
        const share = target.scale === this.scale ? progress : (1 / this.scale - 1 / scale) / (1 / this.scale - 1 / target.scale);
        return PanZoomTransform.make({ center: Point.lerp(this.center, target.center, share), scale, angle: this.angle + normalizeAngle(target.angle - this.angle) * progress });
    }

    // --- [LIMITS]

    panRange(bounds: Box, viewport: Size): { readonly x: Range; readonly y: Range } {
        const { minX, minY, maxX, maxY } = bounds.transform(this.toMatrix(viewport));
        return { x: getRange(minX, maxX, viewport.width), y: getRange(minY, maxY, viewport.height) };
    }
    clamp(bounds: Option.Option<Box>, viewport: Size, rubberBand?: RubberBand): PanZoomTransform {
        return this.#limit(bounds, viewport, (overscroll, length) => rubberBand?.clamp(overscroll, EDGE, length).value ?? 0);
    }
    withoutResistance(bounds: Option.Option<Box>, viewport: Size, rubberBand?: RubberBand): PanZoomTransform {
        return this.#limit(bounds, viewport, (offset, length) => rubberBand?.invert(offset, EDGE, length) ?? offset);
    }
    #limit(bounds: Option.Option<Box>, viewport: Size, overscroll: (distance: number, length: number) => number): PanZoomTransform {
        return Option.match(bounds, {
            onNone: () => this,
            onSome: (box) => {
                const { x, y } = this.panRange(box, viewport);
                const correction = (range: Range, length: number) => {
                    const shift = Number.clamp(0, range);
                    return Math.abs(shift) < SUBPIXEL ? 0 : shift + overscroll(-shift, length);
                };
                const limitedTransform = this.pan(Point.of(correction(x, viewport.width), correction(y, viewport.height)));
                return limitedTransform === this ? this : PanZoomTransform.make({ ...limitedTransform, isFitted: this.isFitted });
            },
        });
    }
}

// --- [VALUES] --------------------------------------------------------------------------

const SUBPIXEL = 2 ** -16;

const EDGE = { minimum: 0, maximum: 0 };

// --- [OPERATIONS] ----------------------------------------------------------------------

const rotate = ({ x, y }: Point, angle: number, scale: number): Point => {
    const cosine = scale * Math.cos(angle);
    const sine = scale * Math.sin(angle);
    return Point.of(cosine * x - sine * y, sine * x + cosine * y);
};

const normalizeAngle = (angle: number): number => angle - 2 * Math.PI * Math.round(angle / (2 * Math.PI));

const getRange = (start: number, end: number, length: number): Range => {
    const gap = length - (end - start);
    return gap > 0 ? { minimum: gap / 2 - start, maximum: gap / 2 - start } : { minimum: length - end, maximum: -start };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanZoomTransform };
