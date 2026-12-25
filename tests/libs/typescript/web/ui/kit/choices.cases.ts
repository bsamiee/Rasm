import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Combobox, Select, SelectValue } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const ROW = { boxSizing: 'border-box', inlineSize: '120px', blockSize: '24px' } as const;

const LAYER = { margin: '0', border: '0', padding: '0' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Toggled: { open: Schema.Boolean }, Picked: { value: SelectValue }, Typed: { text: Schema.String }, Previewed: { value: Schema.NullOr(Schema.String) }, Sent: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const ChoiceForm = Html.component({
    name: 'ChoiceForm',
    props: Schema.Struct({ kind: Schema.Literals(['select', 'field', 'search']), labels: Schema.Array(Schema.String), value: SelectValue }),
    model: Schema.Struct({ open: Schema.Boolean, value: SelectValue, text: Schema.String, preview: Schema.NullOr(Schema.String), log: Schema.Array(Schema.String) }),
    message: Message,
}).make({
    init: ({ props }) => ({ open: false, value: props.value, text: '', preview: null, log: [] }),
    update: {
        Toggled: ($, { open }) => $.evolve({ open, log: [...$.model.log, open ? 'open' : 'close'] }),
        Picked: ($, { value }) => $.evolve({ value, log: [...$.model.log, `pick ${[value].flat().join('+')}`] }),
        Typed: ($, { text }) => $.evolve({ text }),
        Previewed: ($, { value }) => $.evolve({ preview: value }),
        Sent: ($) => $.evolve({ log: [...$.model.log, 'send'] }),
    },
    view: (h, { open, value, text, preview, log }) => {
        const { kind, labels } = h.props;
        const items = labels.map((label) => ({ value: label, label }));
        const several = typeof value === 'object' && value !== null;
        const shared = {
            RequestedOpen: () => Message.Toggled({ open: true }),
            RequestedClose: () => Message.Toggled({ open: false }),
            Picked: (event: { readonly value: typeof value }) => Message.Picked({ value: event.value }),
            Highlighted: (event: { readonly value: string | null }) => Message.Previewed({ value: event.value }),
            Settled: () => undefined,
        };
        return h.form
            .style({ padding: '40px' })
            .on('submit', Message.Sent(), { preventDefault: true })
            .children(
                kind === 'select'
                    ? Select(h, {
                          props: { open, value, items, modal: false, alignItemWithTrigger: false },
                          onEmit: shared,
                          view: (select) =>
                              h.div.children(
                                  select.label(h.div).children('Fruit'),
                                  select.trigger(h.button.style(ROW)).children(select.value(h.span)),
                                  select.positioner(h.div.style(LAYER)).children(
                                      select.popup(h.div.style({ padding: '16px', maxBlockSize: '192px', overflow: 'auto' })).children(
                                          items.map((item) => select.item({ element: h.div.style(ROW), value: item.value }).children(item.label)),
                                          select.separator(h.div),
                                      ),
                                  ),
                              ),
                      })
                    : Combobox(h, {
                          props: { open, value, items, inputValue: text, inputInPopup: kind === 'search', multiple: several, autoHighlight: several },
                          onEmit: { ...shared, RequestedInputValue: ({ inputValue }) => Message.Typed({ text: inputValue }) },
                          view: (combobox) => {
                              const input = combobox.input(h.input.attr('aria-label', kind === 'search' ? 'Search' : 'Fruit').style(ROW));
                              return h.div.children(
                                  kind === 'search' ? combobox.trigger(h.button.attr('aria-label', 'Fruit').style(ROW)).children(combobox.value(h.span)) : input,
                                  combobox
                                      .positioner(h.div.style(LAYER))
                                      .children(
                                          combobox
                                              .popup(h.div.style({ padding: '16px' }))
                                              .children(kind === 'search' ? input : undefined, combobox.list(h.div.style({ maxBlockSize: '192px', overflow: 'auto' })).children(combobox.items.map((item) => combobox.item({ element: h.div.style(ROW), value: item.value }).children(item.label)))),
                                      ),
                              );
                          },
                      }),
                h.output.attr('aria-label', 'Log').children(log.join(' ')),
                h.output.attr('aria-label', 'Preview').children(preview ?? 'none'),
            );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const fruits = ['Apple', 'Apricot', 'Banana', 'Blueberry', 'Cherry', 'Grape', 'Kiwi', 'Lemon', 'Orange', 'Peach', 'Pear', 'Zucchini'];

const ChoicesCases = Case.make(ChoiceForm, {
    select: { props: { kind: 'select', labels: fruits, value: null } },
    rows: { props: { kind: 'select', labels: Array.makeBy(30, (index) => `Row ${index + 1}`), value: null } },
    cities: { props: { kind: 'select', labels: ['Zebra', 'École', 'Oslo'], value: null } },
    field: { props: { kind: 'field', labels: fruits, value: null } },
    search: { props: { kind: 'search', labels: fruits, value: null } },
    chosen: { props: { kind: 'search', labels: fruits, value: 'Orange' } },
    tags: { props: { kind: 'search', labels: fruits, value: [] } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChoicesCases };
