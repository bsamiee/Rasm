import { translate } from '@rasm/intl/translate';
import { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { Option, Schema, Struct } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { type ButtonElement, NumberField, NumberFieldProps } from 'effect/ui/kit';
import { Minus, Plus, X } from 'lucide';
import { Icon } from '#/display/icon';
import { InputField } from '#/input/field';
import type { Localized } from '#/localized';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const InputRef = Html.ref('InputNumberInput', 'input');

const texts = translate(
    'en',
    { clear: 'Clear', increase: 'Increase', decrease: 'Decrease', unreadable: (text: string) => `“${text}” is not a number` },
    { ar: { clear: 'مسح', increase: 'زيادة', decrease: 'إنقاص', unreadable: (text) => `«${text}» ليس رقمًا` }, fa: { clear: 'پاک کردن', increase: 'افزایش', decrease: 'کاهش', unreadable: (text) => `«${text}» عدد نیست` } },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Value = Schema.NullOr(Schema.Finite);

const Events = UiSchema.TaggedEnum({ Updated: { value: Schema.Finite }, Committed: { value: Schema.Finite }, Cleared: {} });

const Message = UiSchema.TaggedEnum({ Typed: { value: Value }, Ended: { value: Value }, Rejected: { text: Schema.String }, Cleared: {} });

interface InputNumber<Msg, R = never> extends InputField<number, Msg, R>, Pick<NumberFieldProps, 'format' | 'name'> {
    readonly scale?: NumericScale | undefined;
    readonly unit?: string | undefined;
    readonly placeholder?: string | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const initial = { draft: Option.none(), edited: false, rejectedText: Option.none() };

const Draft = Html.component({
    name: 'InputNumberDraft',
    props: Schema.Struct({ value: Value, uncontrolled: Schema.Boolean, scale: Schema.optional(NumericScale), ...Struct.pick(NumberFieldProps.fields, ['format', 'locale', 'name', 'disabled', 'readOnly', 'required']) }),
    model: Schema.Struct({ draft: Schema.Option(Value), edited: Schema.Boolean, rejectedText: Schema.Option(Schema.String) }),
    message: Message,
    events: Events,
}).make({
    init: () => initial,
    update: {
        Typed: ($, { value }) => $.set({ draft: $.props.uncontrolled ? Option.some(value) : Option.none(), edited: true, rejectedText: Option.none() }).emit(value === null ? Events.Cleared() : Events.Updated({ value })),
        Rejected: ($, { text }) => $.evolve({ rejectedText: Option.some(text) }),
        Ended: ($, { value }) => $.evolve({ draft: Option.none(), edited: false }).emit(...(value === null || !$.model.edited ? [] : [Events.Committed({ value })])),
        Cleared: ($) =>
            $.set(initial)
                .emit(Events.Cleared())
                .run(Command.asNoop(HtmlCommand.Focus.make({ ref: InputRef }))),
    },
    parts: (p, { draft, rejectedText }) => {
        const { value, scale } = p.props;
        const currentValue = Option.getOrElse(draft, () => value);
        return p.child(NumberField, {
            props: { value: currentValue, min: scale?.minimum, max: scale?.maximum, step: scale?.increment, snapOnStep: scale?.step !== undefined, ...Struct.omit(p.props, ['value', 'scale', 'uncontrolled']) },
            onEmit: { Updated: (event) => Message.Typed({ value: event.value }), Committed: (event) => Message.Ended({ value: event.value }), Rejected: ({ text }) => Message.Rejected({ text }) },
            parts: (number) => ({
                ...number,
                rejectedText,
                input: p.part(number.input, (b) => b.ref(InputRef).on('change', Message.Ended({ value: currentValue }))),
                clear: p.part('button', (b) =>
                    b
                        .attr('type', 'button')
                        .on('mousedown', () => undefined, { preventDefault: 'always' })
                        .on('click', Message.Cleared()),
                ),
            }),
        });
    },
});

const InputNumber = <Msg, R = never>(h: Localized<Msg>, { key, value, onUpdate, onCommit, onClear, scale, format, unit, placeholder, name, trailing, ...field }: InputNumber<Msg, R>) => {
    const { busy = false, disabled = false, required = false, errors = [] } = field;
    const isReadOnly = busy || disabled !== false;
    const labels = texts(h.reads.locale);
    return Draft(h, {
        ...(key !== undefined && { key }),
        props: { value, uncontrolled: onUpdate === undefined, scale, format, locale: h.reads.locale?.toString(), name, disabled: disabled !== false, readOnly: busy, required },
        onEmit: { Updated: (event) => onUpdate?.(event.value), Committed: (event) => onCommit?.(event.value), Cleared: () => onClear },
        view: (number) =>
            InputField(
                h,
                {
                    ...field,
                    errors: [...errors, ...Option.toArray(Option.map(number.rejectedText, labels.unreadable))],
                    trailing: unit === undefined || trailing === undefined ? (trailing ?? unit) : [h.span.key('unit').children(unit), h.span.key('trailing').children(trailing)],
                    labelElement: 'label',
                    hasFrame: true,
                    filled: number.inputValue !== '',
                },
                (control) => {
                    const button = (element: ButtonElement<Msg>, label: string, icon: Parameters<typeof Icon>[1]) => Part(element, 'button', { size: 'xs', variant: 'ghost', shape: 'square' }).attr('aria-label', label).children(Icon(h, icon));
                    return number
                        .root(h.span.key('controls').class('part-controls'))
                        .children(
                            number.input(control.control(h.input)).attrs({ placeholder, dir: 'ltr' }),
                            onClear === undefined || number.value === null || isReadOnly ? undefined : button(number.clear(h.button.key('clear')), labels.clear, X),
                            button(number.decrement({ element: h.button.key('decrease') }), labels.decrease, Minus),
                            button(number.increment({ element: h.button.key('increase') }), labels.increase, Plus),
                        );
                },
            ),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputNumber };
