import { InteractionClipboard } from '@rasm/web-interaction/clipboard';
import { Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: InteractionClipboard.Event } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = InteractionClipboard.Event.match({ Copied: () => 'copied', Cut: () => 'cut', Pasted: ({ items }) => items.map((item) => `${item['text/plain']}${'text/uri-list' in item ? ` at ${item['text/uri-list']}` : ''}`).join(', ') });

// --- [FIXTURES] ------------------------------------------------------------------------

const SheetRows = Html.component({ name: 'SheetRows', props: Schema.Struct(InteractionClipboard.Args.fields), model: Schema.Struct({ log: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ log: [] }),
    update: { Reported: ($, { event }) => $.evolve({ log: [...$.model.log, describe(event)] }) },
    view: (h, { log }) =>
        h.div.children(
            h.div
                .attrs({ role: 'group', 'aria-label': 'Sheets' })
                .onMount(InteractionClipboard(h.props).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(h.button.children('Selected sheets'), h.p.children('Printed at one to fifty'), h.textarea.attr('aria-label', 'Note')),
            h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
        ),
});

const items = [
    { 'text/plain': 'Plan', 'text/uri-list': 'https://example.com/plan' },
    { 'text/plain': 'Section', 'text/uri-list': 'https://example.com/section' },
];

// --- [COMPOSITION] ---------------------------------------------------------------------

const ClipboardCases = Case.make(SheetRows, { editable: { props: { items, accept: ['text/plain'], allowCut: true } }, readOnly: { props: { items } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ClipboardCases };
