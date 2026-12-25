import { translate } from '@rasm/format/translate';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { LocaleProvider } from '#/localization';

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate('en', { skip: 'Skip to content' }, { ar: { skip: 'تخطَّ إلى المحتوى' }, fa: { skip: 'رفتن به محتوا' } });

const SkipLink = Html.component({ name: 'SkipLink', props: Schema.Struct({ target: Schema.String }), model: Schema.Null, message: Schema.Never, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.a.attrs({ href: `#${encodeURIComponent(h.props.target)}`, 'data-skip-link': '', 'data-visually-hidden': 'focusable' }).children(texts(h.reads.locale).skip),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SkipLink };
