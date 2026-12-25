import { Array, Effect, Schema } from 'effect';
import { type View, UiSchema } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Decoration } from '#/decoration';
import { Paint } from '#/paint';
import { Quantity } from '#/quantity';

// --- [TYPES] ---------------------------------------------------------------------------

const beam = Schema.optionalKey(Decoration.Beam);

const Area = UiSchema.TaggedEnum({ Box: { beam }, Text: {}, Border: { width: Schema.Finite, beam } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const paintStyle = ({ paint, area, ...cuts }: Pick<PaintLayer, 'paint' | 'area' | 'mask' | 'maskComposite'>): Html.Style => {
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

const bands = ({ blur, saturation, toward }: NonNullable<PaintLayer['backdrop']>, cuts: Pick<PaintLayer, 'mask' | 'maskComposite'>): readonly Html.Style[] => {
    const count = toward === undefined ? 1 : Math.max(1, Math.ceil(Math.log2(blur)));
    const edge = (step: number) => `${(step * 100) / (count + 1)}%`;
    return Array.makeBy(count, (index) => {
        const tail = index === count - 1 ? '#000 100%' : `#000 ${edge(index + 2)}, #0000 ${edge(index + 3)}`;
        return { '--effect-backdrop': `blur(${blur ** ((index + 1) / count)}px) saturate(${saturation})`, ...Decoration.cut(cuts, toward === undefined ? [] : [`linear-gradient(${toward}deg, #0000 ${edge(index)}, #000 ${edge(index + 1)}, ${tail}) intersect`]) };
    });
};

class PaintLayer extends Schema.Opaque<PaintLayer>()(
    Schema.Struct({
        ...Decoration.fields,
        paint: Schema.Array(Paint).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
        area: Area.pipe(Schema.withConstructorDefault(Effect.succeed(Area.Box({})))),
        glow: Schema.optionalKey(Decoration.Glow),
        backdrop: Schema.optionalKey(Schema.Struct({ blur: Schema.Finite, saturation: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))), toward: Schema.optionalKey(Schema.Finite) })),
    }),
) {
    static readonly Area = Area;

    static style(options: Pick<(typeof PaintLayer)['~type.make.in'], 'paint' | 'area' | 'mask' | 'maskComposite'>): Html.Style {
        return paintStyle(PaintLayer.make(options, { disableChecks: true }));
    }

    static view<Msg, const Content extends View.Children<Msg> = []>(h: Pick<Html.Tags<Msg>, 'span'>, options: (typeof PaintLayer)['~type.make.in'], ...content: Content) {
        const paintLayer = PaintLayer.make(options, { disableChecks: true });
        const { paint, area, glow, backdrop, opacity, blend } = paintLayer;
        const light = Area.guards.Text(area) ? undefined : area.beam;
        const ring = Area.guards.Border(area) && { padding: `${area.width}px`, mask: 'linear-gradient(#000 0 0) content-box exclude, linear-gradient(#000 0 0)' };
        const shape =
            light === undefined
                ? h.span
                      .attr('data-content', content.length > 0 ? '' : undefined)
                      .style(paintStyle(paintLayer))
                      .children(...content)
                : h.span.style(Decoration.cut(paintLayer)).children(h.span.style({ ...ring }).children(Decoration.light(h, paint, light, 'border-box')));
        const glowingShape = Decoration.withGlow(h, glow, shape);
        const opacityStyle = { opacity: `calc(${Quantity.toCss(opacity)})` };
        const layer = { ...paintLayer, mask: [], bleed: Decoration.extent(paintLayer) };
        return backdrop === undefined
            ? Decoration.view(h, 'paint-layer', layer, {}, glowingShape)
            : Decoration.view(h, 'paint-layer', { ...layer, opacity: 1, blend: 'normal' }, {}, [...bands(backdrop, paintLayer).map((band) => h.span.attr('data-backdrop', '').style({ ...band, ...opacityStyle })), h.span.style({ ...opacityStyle, mixBlendMode: blend }).children(...glowingShape)]);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PaintLayer };
