import { OpenTui } from '@effect/ui-opentui';
import { Schema, String } from 'effect';
import { TuiKeymap } from '#/keymap';
import { TuiTheme } from '#/theme';

// --- [OPERATIONS] ----------------------------------------------------------------------

const KeyHints = OpenTui.component({ name: 'KeyHints', model: Schema.Null, message: Schema.Never, reads: { ...TuiTheme.reads, hints: TuiKeymap.shared.hints } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const theme = TuiTheme.from(h.reads);
        const { active, pending } = h.reads.hints;
        return h.box.style({ ...theme.stack('row', 'item'), flexWrap: 'wrap', maxHeight: 1, overflow: 'hidden' }).children(
            String.isNonEmpty(pending) && h.text.style({ ...theme.text('accent-text', { bold: true }), flexShrink: 0 }).children(pending),
            active.map(({ keys, title, continues }) =>
                h.text
                    .key(keys)
                    .style({ ...theme.text('muted'), flexShrink: 0 })
                    .children(h.span.style(theme.text(continues ? 'accent-text' : 'neutral-text', { bold: true })).children(keys), ` ${title}`),
            ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyHints };
