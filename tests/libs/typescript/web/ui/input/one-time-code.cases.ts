import { InputOneTimeCode } from '@rasm/web-ui/input/one-time-code';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Redacted, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Code = Schema.Redacted(Schema.String);

const Message = UiSchema.TaggedEnum({ Updated: { code: Code }, Completed: { code: Code }, Checked: {}, Refused: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const CodeProps = Schema.Struct({ code: Schema.String, length: Schema.Int, groupEvery: Schema.Int, accept: Schema.optional(Schema.String) });

const SignIn = Html.component({ name: 'SignIn', props: CodeProps, model: Schema.Struct({ code: Code, isChecking: Schema.Boolean, isRefused: Schema.Boolean, completedCodes: Schema.Array(Schema.String) }), message: Message, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: ({ props: { code } }) => ({ code: Redacted.make(code), isChecking: false, isRefused: false, completedCodes: [] }),
    update: { Updated: ($, { code }) => $.evolve({ code, isRefused: false }), Completed: ($, { code }) => $.evolve({ completedCodes: [...$.model.completedCodes, Redacted.value(code)] }), Checked: ($) => $.evolve({ isChecking: true }), Refused: ($) => $.evolve({ isChecking: false, isRefused: true }) },
    view: (h, { code, isChecking, isRefused, completedCodes }) =>
        h.div.children(
            InputOneTimeCode(h, { ...h.props, label: 'Verification code', description: 'Sent to your phone', errors: isRefused ? ['That code has expired'] : undefined, busy: isChecking, value: code, onUpdate: (value) => Message.Updated({ code: value }), onCommit: (value) => Message.Completed({ code: value }) }),
            h.output.attr('aria-label', 'Code').children(Redacted.value(code)),
            h.output.attr('aria-label', 'Completed').children(completedCodes.join(' | ')),
            h.button.on('click', Message.Checked()).children('Check'),
            h.button.on('click', Message.Refused()).children('Refuse'),
        ),
});

const Region = Html.component({ name: 'Region', props: Schema.Struct({ locale: Schema.String, ...CodeProps.fields }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { locale, ...props } = h.props;
        return LocaleProvider(h, { props: { locale: new Intl.Locale(locale) }, view: ({ lang, dir }) => h.div.attrs({ lang, dir }).children(SignIn(h, { props })) });
    },
});

const sixDigits = { locale: 'en', length: 6, groupEvery: 3 };

// --- [COMPOSITION] ---------------------------------------------------------------------

const OneTimeCodeCases = Case.make(Region, {
    empty: { props: { ...sixDigits, code: '' } },
    partial: { props: { ...sixDigits, code: '12' } },
    complete: { props: { ...sixDigits, code: '123456' } },
    persian: { props: { ...sixDigits, locale: 'fa', code: '1234' } },
    serial: { props: { ...sixDigits, length: 12, groupEvery: 4, accept: '[A-Z0-9]', code: '' } },
    recovery: { props: { ...sixDigits, accept: '[A-Z0-9]', code: '' } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { OneTimeCodeCases };
