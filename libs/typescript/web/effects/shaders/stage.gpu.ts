import { dualGlOptions } from '@typegpu/gl';
import { Predicate, Struct } from 'effect';
import { type TgpuFragmentFn, type TgpuVertexFn, d, std, tgpu } from 'typegpu';

// --- [TYPES] ---------------------------------------------------------------------------

interface AsUniform extends Struct.Lambda {
    <A>(self: A): A extends number ? d.F32 : d.Vec2f;
    readonly '~lambda.out': this['~lambda.in'] extends number ? d.F32 : d.Vec2f;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const triangle = tgpu.vertexFn({ in: { index: d.builtin.vertexIndex }, out: { position: d.builtin.position } })(({ index }) => {
    'use gpu';
    return { position: d.vec4f(std.select(-1, 3, index === 1), std.select(-1, 3, index === 2), 0, 1) };
});

const print = (entry: TgpuVertexFn | TgpuFragmentFn, stage: keyof ReturnType<typeof dualGlOptions>): string => `#version 300 es\nprecision highp float;precision highp int;precision highp sampler2D;${tgpu.resolve([entry], { ...dualGlOptions()[stage], unstable_minify: true })}`;

const Stage = {
    vertex: () => print(triangle, 'vertex'),
    fragment: (main: TgpuFragmentFn) => print(main, 'fragment'),
    uniforms: <const Values extends Readonly<Record<string, number | readonly [number, number]>>>(values: Values) =>
        d.struct(
            Struct.map(
                values,
                Struct.lambda<AsUniform>((value) => (Predicate.isNumber(value) ? d.f32 : d.vec2f)),
            ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stage };
