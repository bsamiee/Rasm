import { Effect, Schema } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { Quantity } from '#/quantity';

// --- [TYPES] ---------------------------------------------------------------------------

const fields = {
    phase: Schema.optionalKey(Quantity.Cycle),
    stack: Schema.Literals(['under', 'over']).pipe(Schema.withConstructorDefault(Effect.succeed('under'))),
    blend: Schema.Literals(['normal', 'multiply', 'screen', 'overlay', 'soft-light', 'hard-light', 'color-dodge', 'color-burn', 'plus-lighter', 'difference', 'exclusion']).pipe(Schema.withConstructorDefault(Effect.succeed('normal'))),
    opacity: Quantity.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    bleed: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const Decoration = {
    fields,
    view: <Msg, C extends View.Children<Msg>>(h: Pick<Html.Tags<Msg>, 'span'>, operation: string, { phase, stack, blend, opacity, bleed }: Schema.Struct.Type<typeof fields>, style: Html.Style, content: C) =>
        h.span
            .attrs({ 'aria-hidden': 'true', 'data-effect': operation, 'data-stack': stack })
            .style({ '--effect-bleed': `${bleed}px`, mixBlendMode: blend, ...style })
            .children(
                h.span
                    .attr('data-phase', phase)
                    .style({ opacity: `calc(${Quantity.toCss(opacity)})` })
                    .children(content),
            ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Decoration };
