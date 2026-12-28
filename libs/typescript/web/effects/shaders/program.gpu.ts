import { UndefinedOr } from 'effect';
import { d, std, tgpu } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { Stage } from '#/shaders/stage.gpu';

// --- [TYPES] ---------------------------------------------------------------------------

type Values = Parameters<typeof Stage.uniforms>[0];

type Draw<Params extends Values, Result> = (p: d.v2f, params: d.InferGPU<ReturnType<typeof Stage.uniforms<Params>>>, before: d.InferGPU<ReturnType<typeof Stage.uniforms<Params>>>) => Result;

interface Pass<Params extends Values> {
    readonly draw: Draw<Params, d.v4f>;
    readonly scale?: number;
    readonly resolution?: number;
    readonly steps?: number | 'halving';
    readonly rate?: number;
    readonly initial?: readonly [number, number, number, number];
    readonly hasMipmaps?: boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const applyInfluence = (pixel: d.v2f) => {
    'use gpu';
    const influence = ShaderInputs.influence.sampleBicubic(ShaderInputs.uv());
    const place = Domain.place(pixel, influence.xy);
    ShaderInputs.light.$ = place.z * (1 + influence.z);
    ShaderInputs.lift.$ = place.z * influence.w;
    return place.xy;
};

const program = <const Params extends Values, const Each extends Values = Record<never, never>>({
    params,
    moves = null,
    settles = 0,
    domain,
    record,
    passes = [],
    quality = 1,
    ...output
}: {
    readonly params: Params;
    readonly moves?: readonly (keyof Params & string)[] | null;
    readonly settles?: number;
    readonly domain?: Partial<{ readonly [Key in keyof typeof Domain.params]: (typeof Domain.params)[Key] extends number ? number : readonly [number, number] }>;
    readonly record?: Each;
    readonly passes?: readonly Pass<Params>[];
    readonly quality?: number;
} & (
    | (Omit<Pass<Params>, 'draw' | 'initial'> & { readonly field: Draw<Params, d.v2f>; readonly color?: never; readonly initial?: readonly [number, number] })
    | (Omit<Pass<Params>, 'draw'> & { readonly color: Draw<Params, d.v4f>; readonly field?: never })
    | { readonly passes: readonly Pass<Params>[]; readonly field?: never; readonly color?: never; readonly initial?: never }
)) => {
    const struct = Stage.uniforms(params);
    const layout = tgpu.bindGroupLayout({ paramValues: { uniform: struct }, beforeValues: { uniform: struct } });
    const { field, color, initial: [x = 0, y = 0, z = 0, w = 0] = [], ...settings } = output;
    const finish =
        UndefinedOr.map(field, (draw): Draw<Params, d.v4f> => (p, values, before) => {
            'use gpu';
            const value = draw(p, values, before);
            const bright = value.x * ShaderInputs.light.$ + ShaderInputs.lift.$;
            const glowing = std.max(bright, 0);
            return d.vec4f(bright, value.y, glowing * value.y, glowing);
        }) ??
        UndefinedOr.map(color, (draw): Draw<Params, d.v4f> => (p, values, before) => {
            'use gpu';
            return draw(p, values, before).mul(std.saturate(ShaderInputs.light.$ + ShaderInputs.lift.$));
        });
    const place: typeof applyInfluence = finish === undefined ? d.vec2f : applyInfluence;
    const stages: readonly Pass<Params>[] = finish === undefined ? passes : [...passes, { ...settings, draw: finish, initial: [x, y, z, w] }];
    return {
        params,
        moves,
        settles,
        domain: { ...Domain.params, ...domain },
        record: { ...record },
        quality,
        colored: field === undefined,
        passes: stages.map(({ draw, scale = 1, resolution = 0, steps = 1, rate = 0, initial = [0, 0, 0, 0], hasMipmaps = false }) => ({
            fragment: Stage.fragment((pixel) => {
                'use gpu';
                return draw(place(pixel), layout.$.paramValues, layout.$.beforeValues);
            }),
            scale,
            resolution,
            steps,
            rate,
            initial,
            hasMipmaps,
        })),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { program };
