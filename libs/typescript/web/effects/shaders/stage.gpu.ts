import { dualGlOptions } from '@typegpu/gl';
import { Predicate, Struct } from 'effect';
import { type TgpuFragmentFn, type TgpuVertexFn, d, std, tgpu } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';

// --- [TYPES] ---------------------------------------------------------------------------

interface AsUniform extends Struct.Lambda {
    <A>(self: A): A extends number ? d.F32 : d.Vec2f;
    readonly '~lambda.out': this['~lambda.in'] extends number ? d.F32 : d.Vec2f;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const uniform = Struct.lambda<AsUniform>((value) => (Predicate.isNumber(value) ? d.f32 : d.vec2f));

const print = (entry: TgpuVertexFn | TgpuFragmentFn): string => `#version 300 es\nprecision highp float;precision highp int;precision highp sampler2D;${tgpu.resolve([entry], { ...dualGlOptions()[entry.shell.entryPoint], unstable_minify: true })}`;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const triangle = tgpu.vertexFn({ in: { index: d.builtin.vertexIndex }, out: { position: d.builtin.position } })(({ index }) => {
    'use gpu';
    return { position: d.vec4f(std.select(-1, 3, index === 1), std.select(-1, 3, index === 2), 0, 1) };
});

const Stage = {
    vertex: () => print(triangle),
    fragment: (draw: (pixel: d.v2f) => d.v4f) =>
        print(
            tgpu.fragmentFn({ in: { pixel: d.builtin.position }, out: d.vec4f })(({ pixel }) => {
                'use gpu';
                ShaderInputs.position.$ = d.vec2f(pixel.xy);
                return draw(pixel.xy);
            }),
        ),
    uniforms: <const Values extends Readonly<Record<string, number | readonly [number, number]>>>(values: Values) => d.struct(Struct.map(values, uniform)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stage };
