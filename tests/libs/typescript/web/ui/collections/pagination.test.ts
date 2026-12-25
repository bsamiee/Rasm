import { assert, it } from '@effect/vitest';
import { Pagination } from '@rasm/web-ui/collections/pagination';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, Effect, Schema } from 'effect';
import { Html, HtmlServer } from 'effect/ui/html';

// --- [FIXTURES] ------------------------------------------------------------------------

const Orders = Html.component({ name: 'Orders', props: Schema.Struct({ page: Schema.Int, total: Schema.Int, presentation: Schema.Literals(['numbers', 'dots']) }), model: Schema.Null, message: Schema.Never, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => Pagination(h, { ...h.props, size: 1, href: (page) => `?page=${page}` }),
});

const listItems = Effect.fnUntraced(function* (page: number, total: number, presentation: 'numbers' | 'dots' = 'numbers') {
    const { html } = yield* HtmlServer.renderToHtml(Orders, { page, total, presentation });
    return html
        .split('<li')
        .filter((item) => /Pagination-(?:ellipsis|page)/v.test(item))
        .map((item) => (item.includes('Pagination-ellipsis') ? null : Number(/\?page=(?<page>\d+)/v.exec(item)?.groups?.['page'])));
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { page: 1, total: 7, expected: [1, 2, 3, 4, 5, 6, 7] },
    { page: 1, total: 8, expected: [1, 2, 3, 4, 5, null, 8] },
    { page: 4, total: 8, expected: [1, 2, 3, 4, 5, null, 8] },
    { page: 5, total: 8, expected: [1, null, 4, 5, 6, 7, 8] },
    { page: 6, total: 12, expected: [1, null, 5, 6, 7, null, 12] },
    { page: 99, total: 12, expected: [1, null, 8, 9, 10, 11, 12] },
])(
    'draws page $page of $total as $expected',
    Effect.fnUntraced(function* ({ page, total, expected }) {
        assert.deepStrictEqual(yield* listItems(page, total), expected);
    }),
);

it.effect(
    'draws as many dots for any page, the current one among them',
    Effect.fnUntraced(function* () {
        const items = yield* Effect.forEach([1, 4, 5, 20], (page) => listItems(page, 20, 'dots'));
        assert.deepStrictEqual(items, [Array.range(1, 7), Array.range(1, 7), Array.range(2, 8), Array.range(14, 20)]);
    }),
);
