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
    arrival: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(false))),
    stack: Schema.Literals(['under', 'over']).pipe(Schema.withConstructorDefault(Effect.succeed('under'))),
    blend: Schema.Literals(['normal', 'multiply', 'screen', 'overlay', 'darken', 'lighten', 'color-dodge', 'color-burn', 'hard-light', 'soft-light', 'difference', 'exclusion', 'hue', 'saturation', 'color', 'luminosity', 'plus-lighter']).pipe(Schema.withConstructorDefault(Effect.succeed('normal'))),
    opacity: Quantity.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    bleed: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
    mask: Schema.Union([Paint, Pattern, SvgFilter]).pipe(Schema.Array, Schema.withConstructorDefault(Effect.succeed([]))),
    combine: Schema.Literals(['add', 'intersect', 'exclude', 'subtract']).pipe(Schema.withConstructorDefault(Effect.succeed('intersect'))),
};

const Glow = Schema.Struct({ blur: Schema.Finite, saturation: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))), opacity: Quantity.pipe(Schema.withConstructorDefault(Effect.succeed(1))) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const cut = ({ mask, combine }: Pick<Schema.Struct.Type<typeof fields>, 'mask' | 'combine'>, first: readonly string[] = []): Html.Style => {
    const layers = [...first, ...mask.map((shape) => `${Predicate.hasProperty(shape, 'toCss') ? shape.toCss() : Paint.toCss(shape)} ${combine}`)];
    return layers.length > 0 ? { mask: layers.join(', ') } : {};
};

const Decoration = {
    fields,
    Glow,
    cut,
    gaussianReach: (deviation = 0): number => 3 * deviation,
    lit: <Msg, R>(h: Pick<Html.Tags<Msg>, 'span'>, glow: typeof Glow.Type | undefined, shape: View.Content<Msg, R>) => [glow !== undefined && h.span.style({ filter: `blur(${glow.blur}px) saturate(${glow.saturation})`, opacity: `calc(${Quantity.toCss(glow.opacity)})` }).children(shape), shape] as const,
    view: <Msg, C extends View.Children<Msg>>(h: Pick<Html.Tags<Msg>, 'span'>, operation: string, { phase, arrival, stack, blend, opacity, bleed, ...cuts }: Schema.Struct.Type<typeof fields>, style: Html.Style, content: C) =>
        h.span
            .attrs({ 'aria-hidden': 'true', 'data-effect': operation, 'data-stack': stack, 'data-arrival': arrival ? '' : undefined })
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
