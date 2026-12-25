import { SchemaForm } from '@rasm/web-ui/input/schema-form';
import { SchemaInput } from '@rasm/web-ui/input/schema-input';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Record, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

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

const Message = UiSchema.TaggedEnum({ Submitted: { text: Schema.String } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ShipmentForm = SchemaForm.of(Shipment, (h, form) => [...Record.values(form.fields).map((field) => SchemaInput(h, field)), h.button.key('submit').attr('type', 'submit').children('Send')]);

const Sheet = Html.component({ name: 'Shipment', props: Schema.Struct({ language: Schema.Literals(['en', 'fa']) }), model: Schema.Struct({ submitted: Schema.String }), message: Message }).make({
    init: () => ({ submitted: '' }),
    update: { Submitted: ($, { text }) => $.set({ submitted: text }) },
    view: (h, { submitted }) =>
        LocaleProvider.region(h, {
            locale: new Intl.Locale(h.props.language),
            view: (region, attributes) =>
                region.section
                    .attrs({ ...attributes, 'aria-label': 'Shipment' })
                    .children(
                        ShipmentForm(region, {
                            value: { insured: false, days: [], parcels: [{ code: 'A' }, { code: 'B' }] },
                            onSubmit: ({ recipient, weight, insured, speed, days, parcels, delivery }) => Message.Submitted({ text: [recipient, weight, insured, speed, days.join('+'), parcels.map(({ code }) => code).join('+'), delivery.type].join(' ') }),
                        }),
                        region.output.attr('aria-label', 'Submitted').children(submitted),
                    ),
        }),
});

const SchemaInputCases = Case.make(Sheet, { ltr: { props: { language: 'en' }, layer: AtomRegistry.layer }, rtl: { props: { language: 'fa' }, layer: AtomRegistry.layer } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaInputCases };
