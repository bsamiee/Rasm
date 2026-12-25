import { Pagination } from '@rasm/web-ui/collections/pagination';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ ChangedPage: { page: Schema.Int } });

const Props = Schema.Struct({ page: Schema.Int, total: Schema.Int, presentation: Schema.optionalKey(Schema.Literals(['numbers', 'dots'])), links: Schema.optionalKey(Schema.Boolean) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Orders = Html.component({
    name: 'Orders',
    props: Props,
    model: Schema.Struct({ page: Schema.Int }),
    message: Message,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: ($) => ({ page: $.props.page }),
    update: { ChangedPage: ($, { page }) => $.set({ page }) },
    view: (h, { page }) => {
        const { total, presentation, links = false } = h.props;
        const pages = { page, size: 20, total, presentation };
        return links ? Pagination(h, { ...pages, href: (next) => `?page=${next}` }) : Pagination(h, { ...pages, onPage: (next) => Message.ChangedPage({ page: next }) });
    },
});

const OrdersPage = Html.component({ name: 'OrdersPage', props: Schema.Struct({ ...Props.fields, locale: Schema.String, width: Schema.Finite }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { locale, width, ...props } = h.props;
        return LocaleProvider(h, {
            props: { locale: new Intl.Locale(locale) },
            view: (region) =>
                h.div
                    .attrs(region)
                    .style({ inlineSize: `${width}px` })
                    .children(Orders(h, { props })),
        });
    },
});

const PaginationCases = Case.make(OrdersPage, {
    first: { props: { page: 1, total: 240, locale: 'en', width: 560 } },
    middle: { props: { page: 6, total: 240, locale: 'en', width: 560 } },
    links: { props: { page: 12, total: 240, links: true, locale: 'en', width: 560 } },
    long: { props: { page: 613, total: 24_800, locale: 'en', width: 560 } },
    narrow: { props: { page: 6, total: 240, locale: 'en', width: 280 } },
    persian: { props: { page: 6, total: 240, locale: 'fa', width: 560 } },
    dots: { props: { page: 2, total: 100, presentation: 'dots' as const, locale: 'en', width: 560 } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PaginationCases };
