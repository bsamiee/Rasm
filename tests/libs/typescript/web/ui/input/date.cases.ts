import { InputDate } from '@rasm/web-ui/input/date';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { DateTime, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Stay = Schema.Struct({ start: Schema.DateTimeUtc, end: Schema.DateTimeUtc });

const Message = UiSchema.TaggedEnum({ Set: { startsAt: Schema.DateTimeUtc }, Cleared: {}, Booked: Stay.fields });

// --- [FIXTURES] ------------------------------------------------------------------------

const bookedDays = new Set(['2026-12-26', '2026-12-29']);

const describeBooked = (day: DateTime.Utc) => bookedDays.has(DateTime.formatIsoDateUtc(day)) && 'Fully booked';

const Meeting = Html.component({ name: 'Meeting', props: Schema.Struct({ locale: Schema.String, precision: Schema.optional(Schema.Literals(['day', 'minute'])) }), model: Schema.Struct({ startsAt: Schema.NullOr(Schema.DateTimeUtc) }), message: Message }).make({
    init: () => ({ startsAt: DateTime.makeUnsafe('2026-12-24T21:00:00Z') }),
    update: { Set: ($, { startsAt }) => $.evolve({ startsAt }), Cleared: ($) => $.evolve({ startsAt: null }), Booked: ($) => $.model },
    view: (h, { startsAt }) =>
        LocaleProvider(h, {
            props: { locale: new Intl.Locale(h.props.locale) },
            view: ({ lang, dir }) =>
                h.main
                    .attrs({ lang, dir })
                    .children(
                        InputDate(h, {
                            label: 'Meets',
                            value: startsAt,
                            timeZone: DateTime.zoneMakeNamedUnsafe('Asia/Tehran'),
                            precision: h.props.precision,
                            maximum: DateTime.makeUnsafe('2027-12-31T12:00:00Z'),
                            unavailable: describeBooked,
                            presets: { 'New Year': () => DateTime.makeUnsafe('2027-01-01T12:00:00Z') },
                            onUpdate: (instant) => Message.Set({ startsAt: instant }),
                            onClear: Message.Cleared(),
                        }),
                        h.output.attr('aria-label', 'Value').children(startsAt === null ? 'none' : DateTime.formatIso(startsAt)),
                    ),
        }),
});

const Booking = Html.component({ name: 'Booking', model: Schema.Struct({ stay: Schema.NullOr(Stay) }), message: Message }).make({
    init: () => ({ stay: { start: DateTime.makeUnsafe('2026-12-20T00:00:00Z'), end: DateTime.makeUnsafe('2026-12-22T00:00:00Z') } }),
    update: { Set: ($) => $.model, Cleared: ($) => $.evolve({ stay: null }), Booked: ($, { start, end }) => $.evolve({ stay: { start, end } }) },
    view: (h, { stay }) =>
        h.main.children(
            InputDate(h, { label: 'Stay', range: true, nights: true, value: stay, unavailable: describeBooked, renderDay: (day) => (DateTime.getPartUtc(day, 'day') === 24 ? '€ 90' : undefined), onUpdate: (period) => Message.Booked(period), onClear: Message.Cleared() }),
            h.output.attr('aria-label', 'Value').children(stay === null ? 'none' : [stay.start, stay.end].map(DateTime.formatIsoDateUtc).join(' to ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DateCases = { ...Case.make(Meeting, { english: { props: { locale: 'en-GB' } }, persian: { props: { locale: 'fa-IR' } }, timed: { props: { locale: 'en-GB', precision: 'minute' } } } as const), ...Case.make(Booking, { stay: {} } as const) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { DateCases };
