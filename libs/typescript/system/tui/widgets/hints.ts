import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { Array, Schema } from 'effect';
import { KeyMap } from '#/keymap';
import { Theme } from '#/theme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const KeyHints = OpenTui.component({
    name: 'KeyHints',
    props: Schema.Struct({ ground: Schema.optionalKey(ColorScheme.Ground) }),
    model: Schema.Null,
    message: Schema.Never,
    reads: { theme: Theme.shared, hints: KeyMap.shared },
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { theme, hints } = h.reads;
        const { ground } = h.props;
        return h.box.style({ ...theme.stack('row', 'item'), overflow: 'hidden' }).children(
            Array.isReadonlyArrayNonEmpty(hints.pending) && h.text.style({ ...theme.text('accent', { ground, emphasis: { bold: true } }), flexShrink: 0 }).children(hints.pending.join(' ')),
            hints.active.map(({ keys, label, continues }) =>
                h.text
                    .key(keys)
                    .style({ ...theme.text('muted', { ground }), flexShrink: 0 })
                    .children(h.span.style(theme.text(continues ? 'accent' : 'foreground', { ground, emphasis: { bold: true } })).children(keys), ` ${label}`),
            ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyHints };
