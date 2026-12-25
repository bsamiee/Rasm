import { type TgpuFragmentFn, d, std, tgpu } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { Site } from '#/shaders/site.gpu';
import { Stage } from '#/shaders/stage.gpu';

// --- [TYPES] ---------------------------------------------------------------------------

type Values = Readonly<Record<string, number | readonly [number, number]>>;

type Draw<Params extends Values, Result> = (p: d.v2f, params: d.InferGPU<ReturnType<typeof Stage.uniforms<Params>>>, before: d.InferGPU<ReturnType<typeof Stage.uniforms<Params>>>) => Result;

interface Pass<Params extends Values> {
    readonly draw: Draw<Params, d.v4f>;
    readonly scale?: number;
    readonly across?: number;
    readonly steps?: number | 'halving';
    readonly rate?: number;
    readonly initial?: readonly [number, number, number, number];
    readonly levels?: boolean;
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

const define = <Params extends Values, Each extends Values>({ params, moves = null, settles = 0, domain = {}, record, passes = [], quality = 1 }: Setup<Params, Each>, influenced: boolean, colored: boolean) => {
    const struct = Stage.uniforms(params);
    const layout = tgpu.bindGroupLayout({ paramValues: { uniform: struct }, beforeValues: { uniform: struct } });
    const print = (draw: Draw<Params, d.v4f>): string => {
        const answering: TgpuFragmentFn = tgpu.fragmentFn({ in: { pixel: d.builtin.position }, out: d.vec4f })(({ pixel }) => {
            'use gpu';
            Site.position.$ = d.vec2f(pixel.xy);
            const influence = Site.influence.smooth(Site.uv(d.vec2f()), 0);
            const place = Domain.place(pixel.xy, influence.xy);
            Site.light.$ = place.z * (1 + influence.z);
            Site.lift.$ = place.z * influence.w;
            return draw(place.xy, layout.$.paramValues, layout.$.beforeValues);
        });
        const plain: TgpuFragmentFn = tgpu.fragmentFn({ in: { pixel: d.builtin.position }, out: d.vec4f })(({ pixel }) => {
            'use gpu';
            Site.position.$ = d.vec2f(pixel.xy);
            return draw(pixel.xy, layout.$.paramValues, layout.$.beforeValues);
        });
        return Stage.fragment(influenced ? answering : plain);
    };
    return { params, moves, settles, domain: { ...Domain.params, ...domain }, record: { ...record }, quality, colored, passes: passes.map(({ draw, scale = 1, across = 0, steps = 1, rate = 0, initial = [0, 0, 0, 0], levels = false }) => ({ fragment: print(draw), scale, across, steps, rate, initial, levels })) };
};

const Program = {
    plain: <const Params extends Values>(params: Params, passes: readonly Pass<Params>[]) => define<Params, Readonly<Record<never, number>>>({ params, passes, moves: [] }, false, true),
    field: <const Params extends Values, const Each extends Values = Readonly<Record<never, number>>>({
        draw,
        initial = [0, 0],
        rate,
        across,
        passes = [],
        ...setup
    }: Setup<Params, Each> & { readonly draw: Draw<Params, d.v2f>; readonly initial?: readonly [number, number]; readonly rate?: number; readonly across?: number }) =>
        define(
            {
                ...setup,
                passes: [
                    ...passes,
                    {
                        initial: [...initial, 0, 0],
                        ...(rate !== undefined && { rate }),
                        ...(across !== undefined && { across }),
                        draw: (p, params, before) => {
                            'use gpu';
                            const value = draw(p, params, before);
                            const bright = value.x * Site.light.$ + Site.lift.$;
                            const glowing = std.max(bright, 0);
                            return d.vec4f(bright, value.y, glowing * value.y, glowing);
                        },
                    },
                ],
            },
            true,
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
                            return draw(p, params, before).mul(std.saturate(Site.light.$ + Site.lift.$));
                        },
                    },
                ],
            },
            true,
            true,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Program };
