import { Effect, Schema } from 'effect';
import type { Node, TSL } from 'three/webgpu';
import { SurfaceStyle } from '#/viewport/surface-style';

// --- [VALUES] --------------------------------------------------------------------------

const TURN = 2 * Math.PI;

// --- [TYPES] ---------------------------------------------------------------------------

const Vector = Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite]);

const axis = Vector.pipe(Schema.withConstructorDefault(Effect.succeed([0, 1, 0] as const)));

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Kinds = Schema.TaggedUnion({ Height: { axis }, Distance: { from: Vector }, Attribute: { name: Schema.NonEmptyString }, Slope: { axis }, Aspect: { axis, north: Vector }, Draft: { axis } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const nodeOf = ({ atan, attribute, normalWorld, positionWorld, vec3 }: typeof TSL, value: typeof Kinds.Type): Node<'float'> => {
    const unit = (vector: typeof Vector.Type) => vec3(...vector).normalize();
    const lean = (from: Node<'vec3'>) => atan(normalWorld.cross(from).length(), normalWorld.dot(from));
    return Kinds.match(value, {
        Height: ({ axis: up }) => positionWorld.dot(unit(up)),
        Distance: ({ from }) => positionWorld.distance(vec3(...from)),
        Attribute: ({ name }) => attribute(name, 'float'),
        Slope: ({ axis: up }) => lean(unit(up)),
        Aspect: ({ axis: up, north }) => {
            const east = vec3(...north)
                .cross(vec3(...up))
                .normalize();
            return atan(normalWorld.dot(east), normalWorld.dot(unit(up).cross(east)))
                .div(TURN)
                .fract()
                .mul(TURN);
        },
        Draft: ({ axis: pull }) =>
            lean(unit(pull))
                .sub(Math.PI / 2)
                .negate(),
    });
};

const SurfaceValue = Object.assign(Kinds, {
    lines: SurfaceStyle.define(
        {
            uniforms: {
                interval: Positive,
                origin: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
                every: Schema.Int.check(Schema.isGreaterThan(0)).pipe(Schema.withConstructorDefault(Effect.succeed(5))),
                width: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
                heavier: Positive.pipe(Schema.withConstructorDefault(Effect.succeed(1.8))),
                ink: Schema.NonEmptyString,
            },
            options: { value: Kinds.pipe(Schema.withConstructorDefault(Effect.sync(() => Kinds.cases.Height.make({})))) },
        },
        (shown, { tsl, uniforms: { interval, origin, every, width, heavier, ink }, options: { value } }) => {
            const { dFdx, dFdy, float, max, mix, screenDPR, smoothstep, step, vec2, vec4 } = tsl;
            const measured = nodeOf(tsl, value);
            const across = (difference: Node<'float'>) => (Kinds.guards.Aspect(value) ? difference.sub(difference.div(TURN).round().mul(TURN)) : difference);
            const level = measured.sub(origin).div(interval);
            const slope = vec2(across(dFdx(measured)), across(dFdy(measured)))
                .length()
                .div(interval);
            const line = (steps: Node<'float'>, thickness: Node<'float'>) => {
                const count = level.div(steps);
                const perPixel = slope.div(steps);
                const pixels = thickness.mul(screenDPR);
                const off = count.sub(count.round()).abs().div(perPixel.max(Number.EPSILON));
                const covered = perPixel.mul(pixels.max(1));
                return smoothstep(pixels.sub(1).div(2), pixels.add(1).div(2), off)
                    .oneMinus()
                    .mul(smoothstep(0.35, 0.75, covered).oneMinus());
            };
            const rounding = level
                .abs()
                .max(1)
                .mul(2 ** -19);
            const drawn = max(line(float(1), width), line(every, width.mul(heavier))).mul(step(rounding, slope));
            return vec4(mix(shown.rgb, ink.rgb, drawn.mul(ink.a)), shown.a);
        },
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SurfaceValue };
