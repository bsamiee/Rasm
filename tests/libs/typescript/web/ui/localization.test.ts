import { it } from '@effect/vitest';
import { Badge } from '@rasm/web-ui/display/badge';
import { HeadingLevel } from '@rasm/web-ui/heading-level';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Effect, Schema } from 'effect';
import { Component } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { HtmlPlay, HtmlScene } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const CloseLabel = Html.component({ name: 'CloseLabel', model: Schema.Null, message: Schema.Never, reads: LocaleProvider.reads }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.span(LocaleProvider.text(h.reads.locale).close),
});

const Loading = Component.lazy('Loading', () => Promise.resolve(CloseLabel));

const Article = Html.component({ name: 'Article', model: Schema.Null, message: Schema.Never, reads: LocaleProvider.reads }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const drawCount = (id: string) => h.p.attr('id', id).children(Badge(h, { count: 12, formatLabel: () => '' }), CloseLabel(h, { key: id }));
        return h.article(
            drawCount('before'),
            LocaleProvider(h, {
                props: { locale: new Intl.Locale('fa') },
                view: (attributes) => h.blockquote.attrs({ id: 'region', ...attributes }).children(drawCount('quotation'), HeadingLevel(h, { view: () => drawCount('nested') }), Loading(h, { fallback: () => drawCount('loading') })),
            }),
            drawCount('after'),
        );
    },
});

const Page = Html.component({ name: 'Page', model: Schema.Null, message: Schema.Never }).make({ init: () => null, update: ($) => $.model, view: (h) => LocaleProvider(h, { props: { locale: new Intl.Locale('en') }, view: (attributes) => h.main.attrs(attributes).children(Article(h, {})) }) });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'speaks the language of a region wherever a component draws in it, and the language of the page around it',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Page, {});

        yield* play.expect(Locator.attr('id', 'region')).toHaveAttributes({ lang: 'fa', dir: 'rtl' });
        yield* play.expect(Locator.attr('id', 'region')).toHaveText('۱۲بستن۱۲بستنبستن');
        yield* play.expect(Locator.attr('id', 'before')).toHaveText('12Close');
        yield* play.expect(Locator.attr('id', 'after')).toHaveText('12Close');
    }, Effect.provide(TestHost.layer())),
);

it('speaks the language of a region where something else stands in for a part of it that loads', () => {
    HtmlScene.start(Article, {}).childPending(Loading).expect(Locator.attr('id', 'region')).toHaveText('۱۲۱۲۱۲').expect(Locator.attr('id', 'after')).toHaveText('12');
});
