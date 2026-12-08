import { OpenTui } from '@effect/ui-opentui';
import { Array, Schema } from 'effect';
import { KeyMap } from '#/keymap';
import { Theme } from '#/theme';

// --- [COMPOSITION] ---------------------------------------------------------------------

const KeyHints = OpenTui.component({
    name: 'KeyHints',
    model: Schema.Null,
    message: Schema.Never,
    reads: { theme: Theme.shared, hints: KeyMap.shared },
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { theme, hints } = h.reads;
        return h.box.style(theme.stack('row', 'item')).children(
            Array.isReadonlyArrayNonEmpty(hints.pending) && h.text.style(theme.text('accent', { emphasis: { bold: true } })).children(hints.pending.join(' ')),
            hints.active.map(({ keys, label, continues }) =>
                h.text
                    .key(keys)
                    .style(theme.text('muted'))
                    .children(h.span.style(theme.text(continues ? 'accent' : 'foreground', { emphasis: { bold: true } })).children(keys), ` ${label}`),
            ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyHints };
