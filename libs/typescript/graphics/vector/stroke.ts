import { Effect, Schema } from 'effect';
import { CurveKernel } from '#/kernels/curve';
import { Path } from '#/path';
import type { Point } from '#/point';
import { Region } from '#/region';

// --- [MODELS] --------------------------------------------------------------------------

const Length = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

const Dash = Schema.TaggedUnion({
    Solid: {},
    Dashed: { array: Schema.NonEmptyArray(Length).check(Schema.makeFilter((array) => Math.sumPrecise(array) > 0 || 'dash array summing to zero draws a solid stroke')), offset: Schema.Finite },
});

class Stroke extends Schema.Class<Stroke, { readonly brand: unique symbol }>('Stroke')({
    width: Length.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    cap: Path.Cap.pipe(Schema.withConstructorDefault(Effect.succeed('butt' as const))),
    join: Path.Join.pipe(Schema.withConstructorDefault(Effect.succeed(Path.Join.cases.Miter.make({ limit: 4 })))),
    pattern: Dash.pipe(Schema.withConstructorDefault(Effect.succeed(Dash.cases.Solid.make({})))),
}) {
    // --- [SCHEMAS]

    static readonly Dash = Dash;

    // --- [OPERATIONS]

    dash(path: Path): Path {
        return Dash.match(this.pattern, {
            Solid: () => path,
            Dashed: ({ array, offset }) => Path.make({ contours: CurveKernel.contours(CurveKernel.item(path.contours).dash({ dashArray: [...array], dashOffset: offset, insert: false })) }),
        });
    }
    outline(path: Path): Region {
        return Region.of(this.width > 0 ? Path.make({ contours: CurveKernel.contours(CurveKernel.item(this.dash(path).contours).outline({ width: this.width, cap: this.cap, ...CurveKernel.corner(this.join), insert: false })) }) : Path.empty);
    }
    contains(path: Path, point: Point): boolean {
        return this.outline(path).contains(point);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stroke };
