import { it } from '@effect/vitest';
import { DisplayAvatar } from '@rasm/web-ui/display/avatar';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Effect, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const LocalizedAvatar = Html.component({ name: 'LocalizedAvatar', props: Schema.Struct({ name: Schema.String, locale: Schema.String }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => LocaleProvider(h, { props: { locale: new Intl.Locale(h.props.locale) }, view: (locale) => h.div.attrs(locale).children(DisplayAvatar(h, { props: { name: h.props.name } })) }),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { name: 'ipek yılmaz', locale: 'tr', initials: 'İY', dir: 'ltr' },
    { name: '«e\u0301mile de gaulle»', locale: 'fr', initials: 'E\u0301G', dir: 'ltr' },
    { name: 'علی رضایی', locale: 'fa', initials: 'عر', dir: 'rtl' },
])(
    'renders grapheme initials and locale direction for $name',
    Effect.fnUntraced(function* ({ name, locale, initials, dir }) {
        const play = yield* HtmlPlay.make(LocalizedAvatar, { name, locale });
        yield* play.expect(HtmlLocator.role('img', { name })).toHaveAccessibleName(name);
        yield* play.expect(Locator.attr('data-avatar-fallback')).toHaveText(initials);
        yield* play.expect(Locator.attr('lang', locale)).toHaveAttributes({ lang: locale, dir });
    }, Effect.provide(TestHost.layer())),
);
