import { Color } from '@rasm/color/color';
import { InputColor } from '@rasm/web-ui/input/color';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Result, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Moved: { color: Color }, Saved: { color: Color } });

// --- [FIXTURES] ------------------------------------------------------------------------

const parse = (css: string) => Result.getOrThrow(Color.parse(css));

const ColorPage = Html.component({
    name: 'ColorPage',
    props: Schema.Struct({ color: Color, opacity: Schema.optionalKey(Schema.Boolean), wide: Schema.optionalKey(Schema.Boolean) }),
    model: Schema.Struct({ color: Color, saves: Schema.Int }),
    message: Message,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: ({ props }) => ({ color: props.color, saves: 0 }),
    update: { Moved: ($, { color }) => $.evolve({ color }), Saved: ($, { color }) => $.evolve({ color, saves: (saves) => saves + 1 }) },
    view: (h, { color, saves }) =>
        h.main.children(
            InputColor(h, {
                label: 'Accent',
                value: color,
                opacity: h.props.opacity === true,
                gamuts: h.props.wide === true ? ['P3', 'sRGB'] : ['sRGB'],
                backdrop: Color.white,
                swatches: [{ label: 'Brick', color: h.props.color }],
                onUpdate: (next) => Message.Moved({ color: next }),
                onCommit: (next) => Message.Saved({ color: next }),
            }),
            h.output.attr('aria-label', 'Value').children(color.toHex()),
            h.output.attr('aria-label', 'Saves').children(`${saves}`),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ColorCases = Case.make(ColorPage, { brick: { props: { color: parse('#aa3b2f') } }, gray: { props: { color: parse('#808080') } }, wide: { props: { color: parse('color(display-p3 1 0 0)'), wide: true, opacity: true } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ColorCases };
