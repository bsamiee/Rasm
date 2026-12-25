import { FocusWithin } from '@rasm/web-interaction/focus/within';
import { EditKeys } from '@rasm/web-interaction/keyboard/edit';
import { Option, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const Box = Html.ref('Box', 'div');

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Began: {}, Typed: { field: Schema.Literals(['number', 'note']), text: Schema.String }, Reported: { event: EditKeys.Event } });

const Sheet = Schema.Struct({ number: Schema.String, note: Schema.String });

// --- [FIXTURES] ------------------------------------------------------------------------

const SheetTitle = Html.component({ name: 'SheetTitle', props: Sheet, model: Schema.Struct({ saved: Sheet, draft: Schema.Option(Sheet), wrong: Schema.Boolean }), message: Message }).make({
    init: ($) => ({ saved: { ...$.props }, draft: Option.none(), wrong: false }),
    update: {
        Began: ($) => $.evolve({ draft: Option.some($.model.saved), wrong: false }).run(FocusWithin.make({ ref: Box })),
        Typed: ($, { field, text }) => $.evolve({ draft: Option.map($.model.draft, (draft) => ({ ...draft, [field]: text })) }),
        Reported: ($, { event }) => {
            const saved = Option.getOrElse($.model.draft, () => $.model.saved);
            const wrong = !/^A-\d{3}$/v.test(saved.number);
            const kept = wrong ? $.evolve({ wrong }) : $.set({ saved, draft: Option.none(), wrong });
            return (EditKeys.Event.guards.Committed(event) ? kept : $.set({ saved: $.model.saved, draft: Option.none(), wrong: false })).run(FocusWithin.make({ ref: Box }));
        },
    },
    view: (h, { saved, draft, wrong }) =>
        h.div.children(
            h.div
                .ref(Box)
                .onMount(EditKeys().pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(
                    Option.match(draft, {
                        onNone: () => h.button.on('click', Message.Began()).children(`Edit ${saved.number}`),
                        onSome: ({ number, note }) => [
                            h.textarea
                                .key('note')
                                .attr('aria-label', 'Note')
                                .value(note)
                                .on('input', ({ value }) => Message.Typed({ field: 'note', text: value })),
                            h.input
                                .key('number')
                                .attrs({ 'aria-label': 'Number', 'aria-invalid': wrong ? 'true' : undefined })
                                .value(number)
                                .on('input', ({ value }) => Message.Typed({ field: 'number', text: value })),
                        ],
                    }),
                ),
            h.output.attr('aria-label', 'Saved').children(`${saved.number} ${saved.note}`),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditCases = Case.make(SheetTitle, { reading: { props: { number: 'A-101', note: 'Plan' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { EditCases };
