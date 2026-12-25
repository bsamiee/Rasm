import { Locale } from '@rasm/format/locale';
import { translate } from '@rasm/format/translate';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { DirectionProvider } from 'effect/ui/kit';
import { ar } from '#/locales/ar';
import { en } from '#/locales/en';
import { fa } from '#/locales/fa';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Messages = {
    direction: (reads: { readonly direction?: { readonly direction: 'ltr' | 'rtl' } | undefined; readonly locale?: Intl.Locale | undefined }): 'ltr' | 'rtl' => reads.direction?.direction ?? reads.locale?.getTextInfo().direction ?? 'ltr',
    Locale: Html.component({ name: 'Locale', props: Schema.Struct({ locale: Locale }), model: Schema.Null, message: Schema.Never, shares: { value: ({ props }) => props.locale, schema: Locale } }).make({
        init: () => null,
        update: ($) => $.model,
        parts: (p) => p.child(DirectionProvider, { props: { direction: p.props.locale.getTextInfo().direction }, parts: ({ direction }) => ({ lang: p.props.locale.baseName, dir: direction }) }),
    }),
    builtin: translate('en', en, { ar, fa }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Messages };
