import { InputTime } from '@rasm/web-ui/input/time';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { TimeOfDay } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Set: { time: TimeOfDay }, Cleared: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Opening = Html.component({ name: 'Opening', props: Schema.Struct({ locale: Schema.String, step: Schema.optional(Schema.String), presentation: Schema.optional(Schema.Literals(['field', 'wheels'])) }), model: Schema.Struct({ time: Schema.NullOr(TimeOfDay) }), message: Message }).make({
    init: () => ({ time: TimeOfDay.make('14:30') }),
    update: { Set: ($, { time }) => $.evolve({ time }), Cleared: ($) => $.evolve({ time: null }) },
    view: (h, { time }) =>
        LocaleProvider(h, {
            props: { locale: new Intl.Locale(h.props.locale) },
            view: ({ lang, dir }) =>
                h.main
                    .attrs({ lang, dir })
                    .children(
                        InputTime(h, { label: 'Opens', value: time, minimum: TimeOfDay.make('08:00'), maximum: TimeOfDay.make('18:00'), step: '15 minutes', presentation: h.props.presentation, onUpdate: (selectedTime) => Message.Set({ time: selectedTime }), onClear: Message.Cleared() }),
                        h.button.children('Next'),
                        h.output.attr('aria-label', 'Value').children(`${time}`),
                    ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TimeCases = Case.make(Opening, { american: { props: { locale: 'en-US' } }, persian: { props: { locale: 'fa-IR' } }, native: { props: { locale: 'en-GB', presentation: 'wheels' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TimeCases };
