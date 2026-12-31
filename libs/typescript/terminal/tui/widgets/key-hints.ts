import { OpenTui } from '@effect/ui-opentui';
import { Array, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiScreen } from '#/screen';
import { TuiTheme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Resized: { width: Schema.Int } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const KeyHints = OpenTui.component({
    name: 'KeyHints',
    props: Schema.Struct({ full: Schema.optional(Schema.Boolean), justifyContent: Schema.optional(Schema.Literals(['flex-start', 'center', 'flex-end'])) }),
    model: Schema.UndefinedOr(Schema.Int),
    message: Message,
    reads: { ...TuiTheme.reads, hints: TuiKeymap.shared.hints },
}).make({
    init: () => undefined,
    update: (_, { width }) => width,
    view: (h, width = Infinity) => {
        const theme = TuiTheme.from(h.reads);
        const { active, pending } = h.reads.hints;
        const { full = false, justifyContent = 'flex-start' } = h.props;
        const wrapped = full || pending.length > 0;
        const gap = theme.space('item');
        const hints = active.map(({ keys, title, continues }) => ({ keys: keys.slice(0, full ? keys.length : 1).join(', '), title, continues }));
        const ends = Array.scan(hints, -gap.x, (end, { keys, title }) => end + gap.x + theme.cells(`${keys} ${title}`)).slice(1);
        const fitting = (ends.at(-1) ?? 0) <= width ? hints.length : ends.filter((end) => end + gap.x + theme.cells(theme.glyphs.more) <= width).length;
        const visibleHints = wrapped ? hints : hints.slice(0, fitting);
        const line = { flexShrink: 0, wrapMode: 'none' } as const;
        return h.box
            .style({ flexDirection: 'row', columnGap: gap.x, justifyContent, flexShrink: 1, ...(wrapped ? { flexWrap: 'wrap' } : { flexGrow: 1, maxHeight: 1, overflow: 'hidden' }) })
            .onMount(TuiScreen.measure().pipe(Mount.map((node) => Message.Resized({ width: node.width }))))
            .children(
                pending.length > 0 && h.text.style({ ...theme.text('accent-text', { bold: true }), ...line }).children(pending.join(' ')),
                visibleHints.map(({ keys, title, continues }) =>
                    h.text
                        .key(`${keys} ${title}`)
                        .style({ ...theme.text('muted'), ...line })
                        .children(h.span.style(theme.text(continues ? 'accent-text' : 'neutral-text', { bold: true })).children(keys), ` ${title}`),
                ),
                visibleHints.length < hints.length && h.text.style({ ...theme.text('muted'), ...line }).children(theme.glyphs.more),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyHints };
