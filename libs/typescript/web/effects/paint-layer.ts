import { Array, Effect, Schema } from 'effect';
import { type View, UiSchema } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Decoration } from '#/decoration';
import { Paint } from '#/paint';
import { Quantity } from '#/quantity';

// --- [TYPES] ---------------------------------------------------------------------------

const Area = UiSchema.TaggedEnum({ Box: {}, Text: {}, Border: { width: Schema.Finite } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const painted = ({ paint, area, ...cuts }: PaintLayer): Html.Style => {
    const images = paint.map(Paint.toCss);
    return {
        ...Area.match(area, {
            Box: (): Html.Style => ({ background: images.join(', ') }),
            Text: (): Html.Style => ({ background: images.map((image) => `${image} text`).join(', '), color: 'transparent', printColorAdjust: 'exact' }),
            Border: ({ width }): Html.Style => ({ border: `${width}px solid transparent`, background: images.map((image) => `${image} border-area`).join(', ') }),
        }),
        ...Decoration.cut(cuts),
    };
};

const bands = ({ blur, saturation, toward }: NonNullable<(PaintLayer)['backdrop']>, cuts: Pick<PaintLayer, 'mask' | 'combine'>): readonly Html.Style[] => {
    const count = toward === undefined ? 1 : Math.max(1, Math.ceil(Math.log2(blur)));
    const edge = (step: number) => `${(step * 100) / (count + 1)}%`;
    return Array.makeBy(count, (index) => {
        const tail = index === count - 1 ? '#000 100%' : `#000 ${edge(index + 2)}, #0000 ${edge(index + 3)}`;
        return { backdropFilter: `blur(${blur ** ((index + 1) / count)}px) saturate(${saturation})`, ...Decoration.cut(cuts, toward === undefined ? [] : [`linear-gradient(${toward}deg, #0000 ${edge(index)}, #000 ${edge(index + 1)}, ${tail}) intersect`]) };
    });
};

class PaintLayer extends Schema.Opaque<PaintLayer>()(
    Schema.Struct({
        ...Decoration.fields,
        paint: Schema.Array(Paint).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
        area: Area.pipe(Schema.withConstructorDefault(Effect.succeed(Area.Box()))),
        along: Schema.optionalKey(Schema.Struct({ size: Schema.Finite, at: Quantity })),
        glow: Schema.optionalKey(Decoration.Glow),
        backdrop: Schema.optionalKey(Schema.Struct({ blur: Schema.Finite, saturation: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))), toward: Schema.optionalKey(Schema.Finite) })),
    }),
) {
    static readonly Area = Area;

    static style(options: (typeof PaintLayer)['~type.make.in']): Html.Style {
        return painted(PaintLayer.make(options, { disableChecks: true }));
    }

    static view<Msg, const Content extends View.Children<Msg> = []>(h: Pick<Html.Tags<Msg>, 'span'>, options: (typeof PaintLayer)['~type.make.in'], ...content: Content) {
        const filled = PaintLayer.make(options, { disableChecks: true });
        const { area, along, glow, backdrop, paint, bleed, opacity, blend } = filled;
        const ring = Area.guards.Border(area) && { padding: `${area.width}px`, mask: 'linear-gradient(#000 0 0) content-box exclude, linear-gradient(#000 0 0)' };
        const shape =
            along === undefined
                ? h.span.style(painted(filled)).children(...content)
                : h.span.style(Decoration.cut(filled)).children(h.span.style({ ...ring }).children(h.span.style({ background: paint.map(Paint.toCss).join(', '), inlineSize: `${along.size}px`, aspectRatio: '1', inset: 'auto', offsetPath: 'border-box', offsetDistance: `calc(${Quantity.toCss(along.at)} * 100%)` })));
        const seen = { opacity: `calc(${Quantity.toCss(opacity)})` };
        const drawn = Decoration.lit(h, glow, shape);
        const layer = { ...filled, mask: [], bleed: Math.max(bleed, Decoration.gaussianReach(glow?.blur)) };
        return backdrop === undefined
            ? Decoration.view(h, 'paint-layer', layer, {}, drawn)
            : Decoration.view(h, 'paint-layer', { ...layer, opacity: 1, blend: 'normal' }, {}, [...bands(backdrop, filled).map((band) => h.span.style({ ...band, ...seen })), h.span.style({ ...seen, mixBlendMode: blend }).children(...drawn)]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PaintLayer };
