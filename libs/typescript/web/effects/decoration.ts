import { Effect, Predicate, Schema } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Paint } from '#/paint';
import { Pattern } from '#/pattern';
import { Quantity } from '#/quantity';
import { SvgFilter } from '#/svg-filter';

// --- [TYPES] ---------------------------------------------------------------------------

const fields = {
    phase: Schema.optionalKey(Quantity.Cycle),
    entrance: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
    stack: Schema.Literals(['under', 'over']).pipe(Schema.withConstructorDefault(Effect.succeed('under'))),
    blend: Schema.Literals(['normal', 'multiply', 'screen', 'overlay', 'darken', 'lighten', 'color-dodge', 'color-burn', 'hard-light', 'soft-light', 'difference', 'exclusion', 'hue', 'saturation', 'color', 'luminosity', 'plus-lighter']).pipe(Schema.withConstructorDefault(Effect.succeed('normal'))),
    opacity: Quantity.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    bleed: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    mask: Schema.Union([Paint, Pattern, SvgFilter]).pipe(Schema.Array, Schema.withConstructorDefault(Effect.succeed([]))),
    maskComposite: Schema.Literals(['add', 'intersect', 'exclude', 'subtract']).pipe(Schema.withConstructorDefault(Effect.succeed('intersect'))),
};

const Glow = Schema.Struct({ blur: Schema.Finite, saturation: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))), opacity: Quantity.pipe(Schema.withConstructorDefault(Effect.succeed(1))) });

const Beam = Schema.Struct({ size: Schema.Finite, position: Quantity });

// --- [OPERATIONS] ----------------------------------------------------------------------

const cut = ({ mask, maskComposite }: Pick<Schema.Struct.Type<typeof fields>, 'mask' | 'maskComposite'>, first: readonly string[] = []): Html.Style => {
    const layers = [...first, ...mask.map((shape) => `${Predicate.hasProperty(shape, 'toCss') ? shape.toCss() : Paint.toCss(shape)} ${maskComposite}`)];
    return layers.length > 0 ? { mask: layers.join(', ') } : {};
};

const Decoration = {
    fields,
    Glow,
    Beam,
    cut,
    extent: ({ bleed, glow }: { readonly bleed: number; readonly glow?: typeof Glow.Type }): number => Math.max(bleed, Paint.blurExtent(glow?.blur ?? 0)),
    withGlow: <Msg, R>(h: Pick<Html.Tags<Msg>, 'span'>, glow: typeof Glow.Type | undefined, shape: View.Content<Msg, R>) => [glow !== undefined && h.span.style({ filter: `blur(${glow.blur}px) saturate(${glow.saturation})`, opacity: `calc(${Quantity.toCss(glow.opacity)})` }).children(shape), shape] as const,
    light: <Msg>(h: Pick<Html.Tags<Msg>, 'span'>, paint: readonly (typeof Paint.Type)[], { size, position }: typeof Beam.Type, offsetPath: string) =>
        h.span.style({ background: paint.map(Paint.toCss).join(', '), inlineSize: `${size}px`, aspectRatio: '1', inset: 'auto', offsetPath, offsetDistance: Quantity.toPercentage(position) }),
    view: <Msg, C extends View.Children<Msg>>(h: Pick<Html.Tags<Msg>, 'span'>, operation: string, { phase, entrance, stack, blend, opacity, bleed, ...cuts }: Schema.Struct.Type<typeof fields>, style: Html.Style, content: C) =>
        h.span
            .attrs({ inert: '', 'data-effect': operation, 'data-stack': stack, 'data-entrance': entrance ? '' : undefined })
            .style({ '--effect-bleed': `${bleed}px`, mixBlendMode: blend, ...style })
            .children(
                h.span
                    .attr('data-phase', phase)
                    .style({ opacity: `calc(${Quantity.toCss(opacity)})`, ...cut(cuts) })
                    .children(content),
            ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Decoration };
