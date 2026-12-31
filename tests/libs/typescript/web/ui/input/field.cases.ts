import { InputField } from '@rasm/web-ui/input/field';
import { Record, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Input } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const Scope = Html.ref('Order', 'main');

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Typed: { name: Schema.String, value: Schema.String }, Blurred: { name: Schema.String }, RequestedFocus: { path: Schema.Array(Schema.PropertyKey) } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Order = Html.component({ name: 'Order', props: Schema.Struct({ dir: Schema.Literals(['ltr', 'rtl']), busy: Schema.Boolean }), model: Schema.Struct({ values: Schema.Record(Schema.String, Schema.String), blurredNames: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ values: {}, blurredNames: [] }),
    update: { Typed: ($, { name, value }) => $.evolve({ values: { ...$.model.values, [name]: value } }), Blurred: ($, { name }) => $.evolve({ blurredNames: [...$.model.blurredNames, name] }), RequestedFocus: ($, { path }) => $.run(InputField.Focus.make({ container: Scope, path })) },
    view: (h, { values, blurredNames }) => {
        const text = (name: string, options: Partial<Parameters<typeof InputField<typeof Message.Type>>[1]>) => {
            const value = values[name] ?? '';
            return InputField(h, { key: name, label: name, labelElement: 'label', hasFrame: true, filled: value !== '', onBlur: Message.Blurred({ name }), ...options }, (field) => Input(h, { element: field.control(h.input), props: { value }, onUpdate: (typed) => Message.Typed({ name, value: typed.value }) }));
        };
        return h.main
            .ref(Scope)
            .attr('dir', h.props.dir)
            .children(
                text('Weight', { description: 'Packed, with its box', trailing: 'kg', required: true, busy: h.props.busy }),
                [0, 1].map((row) => text(`Code ${row + 1}`, { path: ['lines', row, 'code'], leading: Button(h, { element: h.button.attr('type', 'button'), onPress: Message.Typed({ name: `Code ${row + 1}`, value: 'A' }) }).children(`Fill ${row + 1}`), errors: row === 1 ? ['Enter a code'] : [] })),
                text('Owner', { disabled: 'Set by the organization' }),
                InputField(h, { key: 'Speed', label: 'Speed', labelElement: 'legend', filled: true, path: ['speed'], warnings: ['Arrives after the weekend'], onBlur: Message.Blurred({ name: 'Speed' }) }, (field) =>
                    field.group(h.div.attr('role', 'radiogroup')).children(
                        ['Slow', 'Fast'].map((speed) =>
                            h.label.key(speed).children(
                                field
                                    .member(h.input.attrs({ type: 'radio', name: 'speed', value: speed }))
                                    .checked((values['Speed'] ?? 'Fast') === speed)
                                    .on('change', () => Message.Typed({ name: 'Speed', value: speed })),
                                speed,
                            ),
                        ),
                    ),
                ),
                Button(h, { onPress: Message.RequestedFocus({ path: ['lines', 1, 'code'] }) }).children('Go to error'),
                Button(h, { onPress: Message.RequestedFocus({ path: ['speed'] }) }).children('Go to speed'),
                h.output.attr('aria-label', 'Blurred').children(blurredNames.join(' ')),
                h.output.attr('aria-label', 'Values').children(Record.collect(values, (name, value) => `${name}=${value}`).join(' ')),
            );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FieldCases = Case.make(Order, { ltr: { props: { dir: 'ltr', busy: false } }, rtl: { props: { dir: 'rtl', busy: false } }, busy: { props: { dir: 'ltr', busy: true } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FieldCases };
