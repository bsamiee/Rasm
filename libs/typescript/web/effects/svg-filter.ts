import { Effect, Record, Schema } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { type SvgNode, svgImage } from '#/svg-image';

// --- [TYPES] ---------------------------------------------------------------------------

const Input = Schema.TaggedUnion({
    Graphic: {},
    Turbulence: { frequency: Schema.Struct({ x: Schema.Finite, y: Schema.Finite }), octaves: Schema.Int, seed: Schema.Int.pipe(Schema.withConstructorDefault(Effect.succeed(0))), type: Schema.Literals(['fractalNoise', 'turbulence']).pipe(Schema.withConstructorDefault(Effect.succeed('fractalNoise'))) },
    Image: { href: Schema.NonEmptyString },
});

const Combine = Schema.TaggedUnion({ Replace: {}, Behind: {}, Around: {}, Cut: {}, Within: { mode: Schema.Literals(['normal', 'multiply', 'screen', 'overlay', 'soft-light']) }, Displace: { distance: Schema.Finite } });

class SvgFilter extends Schema.Class<SvgFilter, { readonly brand: unique symbol }>('SvgFilter')({
    input: Input.pipe(Schema.withConstructorDefault(Effect.succeed({ _tag: 'Graphic' }))),
    blur: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    saturation: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    alpha: Schema.Struct({ gain: Schema.Finite, bias: Schema.Finite }).pipe(Schema.withConstructorDefault(Effect.succeed({ gain: 1, bias: 0 }))),
    grow: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    combine: Combine.pipe(Schema.withConstructorDefault(Effect.succeed({ _tag: 'Replace' }))),
    bleed: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0.1))),
    tile: Schema.Int.pipe(Schema.withConstructorDefault(Effect.succeed(128))),
}) {
    view<Msg>(h: Pick<Html.H<Msg>, 'el' | 'svg'>, id: string) {
        const element = ({ name, attributes, children = [] }: SvgNode): View.BuilderRef<Msg> =>
            h
                .el(name)
                .attrs(Record.map(attributes, (value) => `${value}`))
                .children(...children.map(element));
        return h.svg
            .attrs({ width: '0', height: '0', 'aria-hidden': 'true' })
            .style({ position: 'absolute' })
            .children(element(this.#node(id)));
    }

    toCss(): string {
        return svgImage({ width: this.tile, height: this.tile }, [this.#node('filter'), { name: 'rect', attributes: { width: '100%', height: '100%', filter: 'url(#filter)' } }]);
    }

    #node(id: string): SvgNode {
        const { input, blur, saturation, alpha, grow, combine, bleed } = this;
        const source = Input.match(input, {
            Graphic: () => ({ in: 'SourceGraphic', nodes: [] }),
            Turbulence: ({ frequency, octaves, seed, type }) => ({ in: 'input', nodes: [{ name: 'feTurbulence', attributes: { type, baseFrequency: `${frequency.x} ${frequency.y}`, numOctaves: octaves, seed, stitchTiles: 'stitch', result: 'input' } }] }),
            Image: ({ href }) => ({ in: 'input', nodes: [{ name: 'feImage', attributes: { href, preserveAspectRatio: 'none', result: 'input' } }] }),
        });
        return {
            name: 'filter',
            attributes: { id, x: -bleed, y: -bleed, width: 1 + 2 * bleed, height: 1 + 2 * bleed, 'color-interpolation-filters': 'sRGB' },
            children: [
                ...source.nodes,
                ...(grow === 0 ? [] : [{ name: 'feMorphology', attributes: { in: source.in, operator: grow < 0 ? 'erode' : 'dilate', radius: Math.abs(grow), result: 'grown' } }]),
                { name: 'feGaussianBlur', attributes: { in: grow === 0 ? source.in : 'grown', stdDeviation: blur } },
                { name: 'feColorMatrix', attributes: { type: 'saturate', values: saturation } },
                { name: 'feComponentTransfer', attributes: { result: 'made' }, children: [{ name: 'feFuncA', attributes: { type: 'linear', slope: alpha.gain, intercept: alpha.bias } }] },
                ...Combine.match(combine, {
                    Replace: () => [],
                    Behind: () => [{ name: 'feComposite', attributes: { in: 'SourceGraphic', in2: 'made', operator: 'over' } }],
                    Around: () => [{ name: 'feComposite', attributes: { in: 'made', in2: 'SourceGraphic', operator: 'out' } }],
                    Cut: () => [{ name: 'feComposite', attributes: { in: 'SourceGraphic', in2: 'made', operator: 'in' } }],
                    Within: ({ mode }) => [
                        { name: 'feBlend', attributes: { in: 'made', in2: 'SourceGraphic', mode } },
                        { name: 'feComposite', attributes: { in2: 'SourceGraphic', operator: 'in' } },
                    ],
                    Displace: ({ distance }) => [{ name: 'feDisplacementMap', attributes: { in: 'SourceGraphic', in2: 'made', scale: distance, xChannelSelector: 'R', yChannelSelector: 'G' } }],
                }),
            ],
        };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SvgFilter };
