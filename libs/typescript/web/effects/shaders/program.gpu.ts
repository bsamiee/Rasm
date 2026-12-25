import { type TgpuFragmentFn, d, std, tgpu } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import { Stage } from '#/shaders/stage.gpu';

// --- [TYPES] ---------------------------------------------------------------------------

type Values = Readonly<Record<string, number | readonly [number, number]>>;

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

interface Setup<Params extends Values, Each extends Values> {
    readonly params: Params;
    readonly moves?: readonly (keyof Params & string)[] | null;
    readonly settles?: number;
    readonly domain?: Partial<{ readonly [Key in keyof typeof Domain.params]: (typeof Domain.params)[Key] extends number ? number : readonly [number, number] }>;
    readonly record?: Each;
    readonly passes?: readonly Pass<Params>[];
    readonly quality?: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const copyPixel = (pixel: d.v2f) => {
    'use gpu';
    return d.vec2f(pixel);
};

const applyInfluence = (pixel: d.v2f) => {
    'use gpu';
    const influence = ShaderInputs.influence.sampleBicubic(ShaderInputs.uv(d.vec2f()), 0);
    const place = Domain.place(pixel, influence.xy);
    ShaderInputs.light.$ = place.z * (1 + influence.z);
    ShaderInputs.lift.$ = place.z * influence.w;
    return place.xy;
};

const define = <Params extends Values, Each extends Values>({ params, moves = null, settles = 0, domain = {}, record, passes = [], quality = 1 }: Setup<Params, Each>, place: typeof copyPixel, colored: boolean) => {
    const struct = Stage.uniforms(params);
    const layout = tgpu.bindGroupLayout({ paramValues: { uniform: struct }, beforeValues: { uniform: struct } });
    const print = (draw: Draw<Params, d.v4f>): string => {
        const main: TgpuFragmentFn = tgpu.fragmentFn({ in: { pixel: d.builtin.position }, out: d.vec4f })(({ pixel }) => {
            'use gpu';
            ShaderInputs.position.$ = d.vec2f(pixel.xy);
            return draw(place(pixel.xy), layout.$.paramValues, layout.$.beforeValues);
        });
        return Stage.fragment(main);
    };
    return {
        params,
        moves,
        settles,
        domain: { ...Domain.params, ...domain },
        record: { ...record },
        quality,
        colored,
        passes: passes.map(({ draw, scale = 1, resolution = 0, steps = 1, rate = 0, initial = [0, 0, 0, 0], hasMipmaps = false }) => ({ fragment: print(draw), scale, resolution, steps, rate, initial, hasMipmaps })),
    };
};

const Program = {
    plain: <const Params extends Values>(params: Params, passes: readonly Pass<Params>[]) => define<Params, Readonly<Record<never, number>>>({ params, passes, moves: [] }, copyPixel, true),
    field: <const Params extends Values, const Each extends Values = Readonly<Record<never, number>>>({
        draw,
        initial = [0, 0],
        rate,
        resolution,
        passes = [],
        ...setup
    }: Setup<Params, Each> & { readonly draw: Draw<Params, d.v2f>; readonly initial?: readonly [number, number]; readonly rate?: number; readonly resolution?: number }) =>
        define(
            {
                ...setup,
                passes: [
                    ...passes,
                    {
                        initial: [...initial, 0, 0],
                        ...(rate !== undefined && { rate }),
                        ...(resolution !== undefined && { resolution }),
                        draw: (p, params, before) => {
                            'use gpu';
                            const value = draw(p, params, before);
                            const bright = value.x * ShaderInputs.light.$ + ShaderInputs.lift.$;
                            const glowing = std.max(bright, 0);
                            return d.vec4f(bright, value.y, glowing * value.y, glowing);
                        },
                    },
                ],
            },
            applyInfluence,
            false,
        ),
    color: <const Params extends Values, const Each extends Values = Readonly<Record<never, number>>>({ draw, passes = [], ...setup }: Setup<Params, Each> & { readonly draw: Draw<Params, d.v4f> }) =>
        define(
            {
                ...setup,
                passes: [
                    ...passes,
                    {
                        draw: (p, params, before) => {
                            'use gpu';
                            return draw(p, params, before).mul(std.saturate(ShaderInputs.light.$ + ShaderInputs.lift.$));
                        },
                    },
                ],
            },
            applyInfluence,
            true,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Program };
