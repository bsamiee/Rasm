import { Color } from '@rasm/color/color';
import { GradientStops } from '@rasm/color/gradient-stops';
import { InputGradient } from '@rasm/web-ui/input/gradient';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Result, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Moved: { value: GradientStops }, Saved: { value: GradientStops } });

// --- [FIXTURES] ------------------------------------------------------------------------

const formatStops = ({ stops }: GradientStops) => stops.map(({ color, position }) => `${color.toHex()} ${position}`).join(', ');

const GradientPage = Html.component({ name: 'GradientPage', props: Schema.Struct({ initial: GradientStops }), model: Schema.Struct({ value: GradientStops, saves: Schema.Int }), message: Message, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: ({ props }) => ({ value: props.initial, saves: 0 }),
    update: { Moved: ($, { value }) => $.evolve({ value }), Saved: ($, { value }) => $.evolve({ value, saves: (saves) => saves + 1 }) },
    view: (h, { value, saves }) =>
        h.main.children(InputGradient(h, { label: 'Sky', value, onUpdate: (next) => Message.Moved({ value: next }), onCommit: (next) => Message.Saved({ value: next }) }), h.output.attr('aria-label', 'Value').children(formatStops(value)), h.output.attr('aria-label', 'Saves').children(`${saves}`)),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const GradientCases = Case.make(GradientPage, {
    three: {
        props: {
            initial: GradientStops.make({
                stops: [
                    { color: Color.black, position: 0 },
                    { color: Result.getOrThrow(Color.parse('#ff0000')), position: 0.3 },
                    { color: Color.white, position: 1 },
                ],
            }),
        },
    },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { GradientCases };
