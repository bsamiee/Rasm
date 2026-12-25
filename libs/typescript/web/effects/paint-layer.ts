import { Array, Effect, Predicate, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Decoration } from '#/decoration';
import { Paint } from '#/paint';
import { Pattern } from '#/pattern';
import { Quantity } from '#/quantity';
import { SvgFilter } from '#/svg-filter';

// --- [TYPES] ---------------------------------------------------------------------------

const Area = UiSchema.TaggedEnum({ Box: {}, Text: {}, Border: { width: Schema.Finite } });

const Options = Schema.Struct({
    ...Decoration.fields,
    paint: Schema.Array(Paint).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    area: Area.pipe(Schema.withConstructorDefault(Effect.succeed(Area.Box()))),
    mask: Schema.Array(Schema.Union([Paint, Pattern, SvgFilter])).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    combine: Schema.Literals(['add', 'intersect', 'exclude', 'subtract']).pipe(Schema.withConstructorDefault(Effect.succeed('intersect'))),
    along: Schema.optionalKey(Schema.Struct({ size: Schema.Finite, at: Quantity })),
    glow: Schema.optionalKey(Schema.Struct({ blur: Schema.Finite, saturation: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))), opacity: Quantity.pipe(Schema.withConstructorDefault(Effect.succeed(1))) })),
    backdrop: Schema.optionalKey(Schema.Struct({ blur: Schema.Finite, saturation: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))), steps: Schema.Int.pipe(Schema.withConstructorDefault(Effect.succeed(1))), angle: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(180))) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const painted = ({ paint, area, mask, combine }: typeof Options.Type): Html.Style => {
    const images = paint.map(Paint.toCss);
    return {
        ...Area.match(area, {
            Box: (): Html.Style => ({ background: images.join(', ') }),
            Text: (): Html.Style => ({ background: images.map((image) => `${image} text`).join(', '), color: 'transparent', printColorAdjust: 'exact' }),
            Border: ({ width }): Html.Style => ({ border: `${width}px solid transparent`, background: images.map((image) => `${image} border-area`).join(', ') }),
        }),
        ...(mask.length > 0 && { maskImage: mask.map((cut) => (Predicate.hasProperty(cut, 'toCss') ? cut.toCss() : Paint.toCss(cut))).join(', '), maskComposite: combine }),
    };
};

const bands = ({ blur, saturation, steps, angle }: NonNullable<(typeof Options.Type)['backdrop']>): readonly Html.Style[] =>
    Array.makeBy(steps, (index) => {
        const edge = (step: number) => `${(step * 100) / (steps + 1)}%`;
        const tail = index === steps - 1 ? '#000 100%' : `#000 ${edge(index + 2)}, #0000 ${edge(index + 3)}`;
        return { backdropFilter: `blur(${blur * 2 ** (index + 1 - steps)}px) saturate(${saturation})`, ...(steps > 1 && { maskImage: `linear-gradient(${angle}deg, #0000 ${edge(index)}, #000 ${edge(index + 1)}, ${tail})` }) };
    });

const PaintLayer = Object.assign(Options, {
    Area,
    style: (options: (typeof Options)['~type.make.in']): Html.Style => painted(Options.make(options, { disableChecks: true })),
    view: <Msg>(h: Pick<Html.Tags<Msg>, 'span'>, options: (typeof Options)['~type.make.in']) => {
        const filled = Options.make(options, { disableChecks: true });
        const { area, along, glow, backdrop, paint, bleed } = filled;
        const ring = Area.guards.Border(area) && { padding: `${area.width}px`, mask: 'linear-gradient(#000 0 0) content-box, linear-gradient(#000 0 0)', maskComposite: 'exclude' };
        const shape =
            along === undefined ? h.span.style(painted(filled)) : h.span.style({ ...ring }).children(h.span.style({ background: paint.map(Paint.toCss).join(', '), inlineSize: `${along.size}px`, aspectRatio: '1', inset: 'auto', offsetPath: 'border-box', offsetDistance: `calc(${Quantity.toCss(along.at)} * 100%)` }));
        return Decoration.view(h, 'paint-layer', { ...filled, bleed: Math.max(bleed, 3 * (glow?.blur ?? 0)) }, {}, [
            ...(backdrop === undefined ? [] : bands(backdrop).map((band) => h.span.style(band))),
            ...(glow === undefined ? [] : [h.span.style({ filter: `blur(${glow.blur}px) saturate(${glow.saturation})`, opacity: `calc(${Quantity.toCss(glow.opacity)})` }).children(shape)]),
            shape,
        ]);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PaintLayer };
