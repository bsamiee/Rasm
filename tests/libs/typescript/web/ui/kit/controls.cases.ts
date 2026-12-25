import { Array, Redacted, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Checkbox, CheckboxGroup, Menu, NumberField, NumberFieldProps, OTPField, RadioGroup, Slider, SliderProps, Toolbar } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Amount = Schema.NullOr(Schema.Finite);

const AmountMessage = UiSchema.TaggedEnum({ Updated: { value: Amount }, Committed: { value: Amount }, Rejected: { text: Schema.String } });

const Position = SliderProps.fields.value;

const CodeMessage = UiSchema.TaggedEnum({ Updated: { value: Schema.Redacted(Schema.String) } });

const OpacityMessage = UiSchema.TaggedEnum({ Moved: { value: Position }, Committed: { value: Position } });

const OrderMessage = UiSchema.TaggedEnum({ Picked: { size: Schema.String }, Sent: {} });

const RightsMessage = UiSchema.TaggedEnum({ Updated: { value: Schema.Array(Schema.String) }, Shared: {} });

const EditMessage = UiSchema.TaggedEnum({ Shown: { open: Schema.Boolean } });

// --- [FIXTURES] ------------------------------------------------------------------------

const AmountField = Html.component({ name: 'AmountField', props: Schema.Struct({ field: NumberFieldProps, copied: Schema.optional(Schema.String) }), model: Schema.Struct({ value: Amount, log: Schema.Array(Schema.String) }), message: AmountMessage }).make({
    init: ({ props }) => ({ value: props.field.value, log: [] }),
    update: { Updated: ($, { value }) => $.evolve({ value }), Committed: ($, { value }) => $.evolve({ log: [...$.model.log, `${value}`] }), Rejected: ($, { text }) => $.evolve({ log: [...$.model.log, `unread ${text}`] }) },
    view: (h, { value, log }) =>
        NumberField(h, {
            props: { ...h.props.field, value },
            onEmit: { Updated: (event) => AmountMessage.Updated({ value: event.value }), Committed: (event) => AmountMessage.Committed({ value: event.value }), Rejected: ({ text }) => AmountMessage.Rejected({ text }) },
            view: (numberField) =>
                h.div.children(
                    numberField.root(h.div).children(numberField.scrubArea({ element: h.span.attr('data-testid', 'scrub').style({ display: 'inline-block', inlineSize: '200px', blockSize: '40px' }) }).children('Drag to change'), numberField.input(h.input.attr('aria-label', 'Amount'))),
                    h.props.copied === undefined ? undefined : h.p.children(h.props.copied),
                    h.output.attr('aria-label', 'Value').children(`${value}`),
                    h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
                ),
        }),
});

const SignInCode = Html.component({ name: 'SignInCode', model: Schema.Struct({ code: Schema.Redacted(Schema.String) }), message: CodeMessage }).make({
    init: () => ({ code: Redacted.make('') }),
    update: { Updated: (_, { value }) => ({ code: value }) },
    view: (h, { code }) =>
        OTPField(h, {
            props: { value: code, length: 4 },
            onEmit: { Updated: ({ value }) => CodeMessage.Updated({ value }), Completed: () => undefined, Rejected: () => undefined },
            view: (field) => h.div.children(field.root(h.div.attr('aria-label', 'Code')).children(Array.makeBy(field.length, (index) => field.input({ element: h.input, index }))), h.output.attr('aria-label', 'Value').children(Redacted.value(code))),
        }),
});

const OpacitySlider = Html.component({ name: 'OpacitySlider', model: Schema.Struct({ value: Position, log: Schema.Array(Schema.String) }), message: OpacityMessage }).make({
    init: () => ({ value: 40, log: [] }),
    update: { Moved: ($, { value }) => $.evolve({ value }), Committed: ($, { value }) => $.evolve({ log: [...$.model.log, Array.ensure(value).join(' ')] }) },
    view: (h, { value, log }) =>
        Slider(h, {
            props: { value },
            onEmit: { Moved: (event) => OpacityMessage.Moved({ value: event.value }), Committed: (event) => OpacityMessage.Committed({ value: event.value }) },
            view: (slider) =>
                h.div
                    .style({ padding: '40px', minBlockSize: '1800px' })
                    .children(
                        slider
                            .root(h.div)
                            .children(
                                slider
                                    .control(h.div.attr('data-testid', 'opacity').style({ display: 'flex', alignItems: 'center', inlineSize: '400px', blockSize: '60px', outline: '1px solid' }))
                                    .children(slider.track(h.div.style({ position: 'relative', inlineSize: '100%', blockSize: '4px' })).children(slider.thumb({ element: h.div.style({ inlineSize: '20px', blockSize: '20px' }), input: h.input.attr('aria-label', 'Opacity') }))),
                            ),
                        h.output.attr('aria-label', 'Value').children(Array.ensure(value).join(' ')),
                        h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
                    ),
        }),
});

const PrintOrder = Html.component({ name: 'PrintOrder', props: Schema.Struct({ size: Schema.NullOr(Schema.String) }), model: Schema.Struct({ size: Schema.NullOr(Schema.String), sent: Schema.Int }), message: OrderMessage }).make({
    init: ({ props }) => ({ size: props.size, sent: 0 }),
    update: { Picked: ($, { size }) => $.evolve({ size }), Sent: ($) => $.evolve({ sent: $.model.sent + 1 }) },
    view: (h, { size, sent }) =>
        h.form
            .on('submit', OrderMessage.Sent(), { preventDefault: true })
            .children(
                Checkbox(h, { props: { checked: true, readOnly: true }, view: (checkbox) => checkbox.root(h.button.attr('aria-label', 'Terms read')) }),
                RadioGroup(h, {
                    props: { value: size, items: [{ value: 'A3' }, { value: 'A4' }], name: 'size', required: true },
                    onEmit: { Picked: ({ value }) => OrderMessage.Picked({ size: value }) },
                    view: (group) => group.root(h.div.attr('aria-label', 'Paper size')).children(['A3', 'A4'].map((value) => group.radio({ element: h.button, value }).children(value))),
                }),
                h.button.children('Send'),
                h.output.attr('aria-label', 'Sent').children(`${sent}`),
            ),
});

const SheetRights = Html.component({ name: 'SheetRights', model: Schema.Struct({ value: Schema.Array(Schema.String), shared: Schema.Boolean }), message: RightsMessage }).make({
    init: () => ({ value: [], shared: false }),
    update: { Updated: ($, { value }) => $.evolve({ value }), Shared: ($) => $.evolve({ shared: true }) },
    view: (h, { value, shared }) =>
        CheckboxGroup(h, {
            props: { value, allValues: ['Read', 'Write'] },
            onEmit: { Updated: (event) => RightsMessage.Updated({ value: event.value }) },
            view: (group) =>
                group
                    .root(h.div)
                    .children(
                        Checkbox(h, { key: 'all', props: { parent: true, indeterminate: shared }, view: (checkbox) => checkbox.root(h.button.attr('aria-label', 'All rights')) }),
                        ...['Read', 'Write'].map((right) => Checkbox(h, { key: right, props: { value: right }, view: (checkbox) => checkbox.root(h.button.attr('aria-label', right)) })),
                        h.button.on('click', RightsMessage.Shared()).children('Share one layer'),
                        h.output.attr('aria-label', 'Rights').children(value.join(' ')),
                    ),
        }),
});

const SheetToolbar = Html.component({ name: 'SheetToolbar', model: Schema.Struct({ open: Schema.Boolean }), message: EditMessage }).make({
    init: () => ({ open: false }),
    update: { Shown: ($, { open }) => $.evolve({ open }) },
    view: (h, { open }) =>
        Toolbar(h, {
            props: { items: [{ value: 'edit' }, { value: 'print' }] },
            view: (toolbar) =>
                toolbar
                    .root(h.div)
                    .children(
                        Menu(h, {
                            props: { open, items: [{ value: 'copy', label: 'Copy' }] },
                            onEmit: { RequestedOpen: () => EditMessage.Shown({ open: true }), RequestedClose: () => EditMessage.Shown({ open: false }), Picked: () => undefined, Highlighted: () => undefined, RequestedQuery: () => undefined, Settled: () => undefined },
                            view: (menu) =>
                                h.div.children(
                                    Button(h, { element: toolbar.button({ element: menu.trigger({ element: h.button }), value: 'edit' }), props: { disabled: true, focusableWhenDisabled: true } }).children('Edit'),
                                    menu.positioner(h.div).children(menu.popup(h.div).children(menu.item({ element: h.div, value: 'copy' }).children('Copy'))),
                                ),
                        }),
                        toolbar.button({ element: h.button, value: 'print' }).children('Print'),
                    ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ControlsCases = {
    ...Case.make(AmountField, {
        american: { props: { field: { value: null, locale: 'en-US' } } },
        persian: { props: { field: { value: null, locale: 'fa-IR' } } },
        copied: { props: { field: { value: null, locale: 'de-DE' }, copied: '1,234.56' } },
        price: { props: { field: { value: 3_031_107.07, step: 0.01, locale: 'en-US' } } },
        count: { props: { field: { value: 0, locale: 'en-US' } } },
    } as const),
    ...Case.make(SignInCode, { code: {} } as const),
    ...Case.make(OpacitySlider, { opacity: {} } as const),
    ...Case.make(PrintOrder, { order: { props: { size: 'A4' } }, unsized: { props: { size: null } } } as const),
    ...Case.make(SheetRights, { rights: {} } as const),
    ...Case.make(SheetToolbar, { refused: {} } as const),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ControlsCases };
