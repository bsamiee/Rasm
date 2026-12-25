import { type TgpuFragmentFn, d, tgpu } from 'typegpu';
import { Domain } from '#/shaders/domain.gpu';
import { Site } from '#/shaders/site.gpu';
import { Stage } from '#/shaders/stage.gpu';

// --- [TYPES] ---------------------------------------------------------------------------

type Values = Readonly<Record<string, number | readonly [number, number]>>;

type Draw<Params extends Values, Result> = (p: d.v2f, params: d.InferGPU<ReturnType<typeof Stage.uniforms<Params>>>, before: d.InferGPU<ReturnType<typeof Stage.uniforms<Params>>>) => Result;

interface Setup<Params extends Values, Each extends Values> {
    readonly params: Params;
    readonly domain?: Partial<{ readonly [Key in keyof typeof Domain.params]: (typeof Domain.params)[Key] extends number ? number : readonly [number, number] }>;
    readonly record?: Each;
    readonly passes?: readonly { readonly draw: Draw<Params, d.v4f>; readonly scale?: number; readonly steps?: number | 'halving'; readonly initial?: readonly [number, number, number, number]; readonly levels?: boolean }[];
    readonly quality?: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const define = <Params extends Values, Each extends Values>({ params, domain = {}, record, passes = [], quality = 1 }: Setup<Params, Each>, finish: Draw<Params, d.v4f> | null) => {
    const struct = Stage.uniforms(params);
    const layout = tgpu.bindGroupLayout({ paramValues: { uniform: struct }, beforeValues: { uniform: struct } });
    const print = (draw: Draw<Params, d.v4f>): string => {
        const main: TgpuFragmentFn = tgpu.fragmentFn({ in: { pixel: d.builtin.position }, out: d.vec4f })(({ pixel }) => {
            'use gpu';
            const place = Domain.place(pixel.xy);
            Site.position.$ = d.vec2f(pixel.xy);
            Site.fade.$ = place.z;
            return draw(place.xy, layout.$.paramValues, layout.$.beforeValues);
        });
        return Stage.fragment(main);
    };
    return { params, domain: { ...Domain.params, ...domain }, record: { ...record }, quality, passes: passes.map(({ draw, scale = 1, steps = 1, initial = [0, 0, 0, 0], levels = false }) => ({ fragment: print(draw), scale, steps, initial, levels })), fragment: finish && print(finish) };
};

const Program = {
    field: <const Params extends Values, const Each extends Values = Readonly<Record<never, number>>>({ draw, initial = [0, 0], passes = [], ...setup }: Setup<Params, Each> & { readonly draw: Draw<Params, d.v2f>; readonly initial?: readonly [number, number] }) =>
        define(
            {
                ...setup,
                passes: [
                    ...passes,
                    {
                        initial: [...initial, 0, 1],
                        draw: (p, params, before) => {
                            'use gpu';
                            const value = draw(p, params, before);
                            return d.vec4f(value.x * Site.fade.$, value.y, 0, 1);
                        },
                    },
                ],
            },
            null,
        ),
    color: <const Params extends Values, const Each extends Values = Readonly<Record<never, number>>>({ draw, ...setup }: Setup<Params, Each> & { readonly draw: Draw<Params, d.v4f> }) =>
        define(setup, (p, params, before) => {
            'use gpu';
            return draw(p, params, before).mul(Site.fade.$);
        }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Program };
