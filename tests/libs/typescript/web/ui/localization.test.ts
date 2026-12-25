import { it } from '@effect/vitest';
import { Badge } from '@rasm/web-ui/display/badge';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Effect, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const CloseLabel = Html.component({ name: 'CloseLabel', model: Schema.Null, message: Schema.Never, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.span(LocaleProvider.text(h.reads.locale).close),
});

const Article = Html.component({ name: 'Article', model: Schema.Null, message: Schema.Never, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.article(
            h.p.attr('id', 'page').children(Badge(h, { count: 12, formatLabel: () => 'pages' }), CloseLabel(h, { key: 'page' })),
            LocaleProvider.region(h, { key: 'quotation', locale: new Intl.Locale('fa'), view: (region, attributes) => region.p.attrs({ id: 'quotation', ...attributes }).children(Badge(region, { count: 12, formatLabel: () => 'صفحه' }), CloseLabel(region, { key: 'quotation' })) }),
        ),
});

const Page = Html.component({ name: 'Page', model: Schema.Null, message: Schema.Never }).make({ init: () => null, update: ($) => $.model, view: (h) => LocaleProvider(h, { props: { locale: new Intl.Locale('en') }, view: (attributes) => h.main.attrs(attributes).children(Article(h, {})) }) });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'speaks the language of a region inside a page of another, in a view function as in a component',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Page, {});

        yield* play.expect(Locator.attr('id', 'page')).toHaveText(/^12.*Close/v);
        yield* play.expect(Locator.attr('id', 'quotation')).toHaveText(/^۱۲[^A-Za-z]*$/v);
        yield* play.expect(Locator.attr('id', 'quotation')).toHaveAttributes({ lang: 'fa', dir: 'rtl' });
    }, Effect.provide(TestHost.layer())),
);
