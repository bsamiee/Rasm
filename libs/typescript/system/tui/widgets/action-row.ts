import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Theme } from '#/theme';

// --- [MODELS] --------------------------------------------------------------------------

const Event = UiSchema.TaggedEnum({ Pressed: { index: Schema.Int } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ActionRow = OpenTui.component({
    name: 'ActionRow',
    props: Schema.Struct({ labels: Schema.NonEmptyArray(Schema.String), selected: Schema.Int, focused: Schema.Boolean, ground: Schema.optional(ColorScheme.Ground) }),
    model: Schema.Null,
    message: Event,
    events: Event,
    reads: { theme: Theme.shared },
}).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    view: (h) => {
        const { theme } = h.reads;
        const { labels, selected, focused, ground } = h.props;
        return h.box.style({ ...theme.stack('row', 'item'), justifyContent: 'flex-end' }).children(
            labels.map((label, index) => {
                const { box, text } = theme.row({ ground, selected: index === selected, focused });
                return h.box
                    .key(label)
                    .style({ ...box, ...theme.inset('inset') })
                    .on('mousedown', Event.Pressed({ index }))
                    .children(h.text.style(text).children(label));
            }),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ActionRow };
