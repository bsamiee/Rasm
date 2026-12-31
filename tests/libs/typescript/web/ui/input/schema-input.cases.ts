import { SchemaForm } from '@rasm/web-ui/input/schema-form';
import { SchemaInput } from '@rasm/web-ui/input/schema-input';
import { Localized } from '@rasm/web-ui/localized';
import { DateTime, Record, Redacted, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Submitted: { text: Schema.String } });

const Shipment = Schema.Struct({
    recipient: Schema.Trim.check(Schema.isNonEmpty({ message: 'Enter a name' })),
    weight: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(1), Schema.isLessThanOrEqualTo(30)),
    departure: Schema.optionalKey(Schema.DateTimeUtcFromString),
    insured: Schema.Boolean,
    speed: Schema.Literals(['slow', 'fast']),
    days: Schema.Array(Schema.Literals(['Monday', 'Tuesday'])),
    parcels: Schema.Array(Schema.Struct({ code: Schema.String.check(Schema.isNonEmpty({ message: 'Enter a code' })) })).check(Schema.isMaxLength(3)),
    delivery: Schema.Union([Schema.Struct({ type: Schema.Literal('door'), street: Schema.String }), Schema.Struct({ type: Schema.Literal('pickup') })]),
    token: Schema.optionalKey(Schema.Redacted(Schema.String)),
    photo: Schema.optionalKey(Schema.File),
});

// --- [FIXTURES] ------------------------------------------------------------------------

const ShipmentForm = SchemaForm.of(Shipment, (h, form) => [...Record.values(form.fields).map((field) => SchemaInput(h, field)), h.button.key('submit').attr('type', 'submit').children('Send')]);

const Sheet = Html.component({ name: 'Shipment', props: Schema.Struct({ language: Schema.Literals(['en', 'fa']), isFilled: Schema.Boolean }), model: Schema.Struct({ submitted: Schema.String }), message: Message, reads: Localized.reads }).make({
    init: () => ({ submitted: '' }),
    update: { Submitted: ($, { text }) => $.set({ submitted: text }) },
    view: (h, { submitted }) =>
        Localized(h, {
            props: { locale: new Intl.Locale(h.props.language) },
            view: (attributes) =>
                h.section
                    .attrs({ ...attributes, 'aria-label': 'Shipment' })
                    .children(
                        ShipmentForm(h, {
                            value: h.props.isFilled ? { recipient: 'Ada', weight: 12, insured: true, speed: 'fast', days: ['Monday'], parcels: [{ code: 'A' }], delivery: { type: 'pickup' } } : { insured: false, days: [], parcels: [{ code: 'A' }, { code: 'B' }] },
                            onSubmit: ({ recipient, weight, departure, insured, speed, days, parcels, delivery, token, photo }) =>
                                Message.Submitted({
                                    text: [recipient, weight, departure && DateTime.formatIso(departure), insured, speed, days.join('+'), parcels.map(({ code }) => code).join('+'), delivery.type, token && Redacted.value(token), photo && `${photo.name} ${photo.size}`].filter((part) => part !== undefined).join(' '),
                                }),
                        }),
                        h.output.attr('aria-label', 'Submitted').children(submitted),
                    ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SchemaInputCases = Case.make(Sheet, { ltr: { props: { language: 'en', isFilled: false }, layer: AtomRegistry.layer }, rtl: { props: { language: 'fa', isFilled: false }, layer: AtomRegistry.layer }, stored: { props: { language: 'en', isFilled: true }, layer: AtomRegistry.layer } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaInputCases };
