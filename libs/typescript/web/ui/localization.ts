import type { Format } from '@rasm/intl/format';
import { Locale } from '@rasm/intl/locale';
import { LocaleKey } from '@rasm/intl/locale-key';
import { translate } from '@rasm/intl/translate';
import { Predicate, Schema } from 'effect';
import type { Component, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { DirectionProvider } from 'effect/ui/kit';

// --- [VALUES] --------------------------------------------------------------------------

const reads = { locale: { provider: LocaleKey, optional: true } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Localized<Msg> extends Html.H<Msg>, Component.SharedHelpers<typeof reads> {}

// --- [OPERATIONS] ----------------------------------------------------------------------

function localize<H extends object>(h: H, locale: Intl.Locale): H & { readonly reads: { readonly locale: Intl.Locale } };
function localize(h: object, locale: Intl.Locale): object {
    const localizedReads = { ...(Predicate.hasProperty(h, 'reads') && Predicate.isObject(h.reads) && h.reads), locale };
    return new Proxy(h, { get: (target, key): unknown => (key === 'reads' ? localizedReads : Reflect.get(target, key)) });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Provider = Html.component({ name: 'Locale', props: Schema.Struct({ locale: Locale }), model: Schema.Null, message: Schema.Never, shares: { key: LocaleKey, value: ({ props }) => props.locale, schema: Locale } }).make({
    init: () => null,
    update: ($) => $.model,
    parts: (p) => p.child(DirectionProvider, { props: { direction: Locale.directionOf(p.props.locale) }, parts: ({ direction }) => ({ lang: p.props.locale.baseName, dir: direction }) }),
});

const LocaleProvider = Object.assign(Provider, {
    reads,
    region: <Msg, H extends Html.H<Msg>, R = never>(h: H & Html.H<Msg>, { key, locale, view }: { readonly key?: string; readonly locale: Intl.Locale; readonly view: (region: H & Localized<Msg>, attributes: { readonly lang: string; readonly dir: 'ltr' | 'rtl' }) => View.Content<Msg, R> }) =>
        Provider(h, { ...(key !== undefined && { key }), props: { locale }, view: (attributes) => view(localize(h, locale), attributes) }),
    text: translate(
        'en',
        {
            close: 'Close',
            position: ({ position, count }: { readonly position: number; readonly count: number }, format: Format) => `${format.number(position)} of ${format.number(count)}`,
            search: 'Search',
            searchPlaceholder: 'Type to search',
            filter: 'Filter',
            clearSearch: 'Clear search',
            noResults: 'No results',
            results: (count: number, format: Format) => format.count(count, { one: 'result', other: 'results' }),
            actions: 'Actions',
            scrollToEnd: 'Go to the end',
            details: 'Details',
            success: 'Success',
            warning: 'Warning',
            danger: 'Error',
        },
        {
            ar: {
                close: 'إغلاق',
                position: ({ position, count }, format) => `${format.number(position)} من ${format.number(count)}`,
                search: 'بحث',
                searchPlaceholder: 'اكتب للبحث',
                filter: 'تصفية',
                clearSearch: 'مسح البحث',
                noResults: 'لا توجد نتائج',
                results: (count, format) => format.plural(count, { zero: 'لا توجد نتائج', one: 'نتيجة واحدة', two: 'نتيجتان', few: `${format.number(count)} نتائج`, many: `${format.number(count)} نتيجة`, other: `${format.number(count)} نتيجة` }),
                actions: 'إجراءات',
                scrollToEnd: 'الانتقال إلى النهاية',
                details: 'التفاصيل',
                success: 'نجاح',
                warning: 'تحذير',
                danger: 'خطأ',
            },
            fa: {
                close: 'بستن',
                position: ({ position, count }, format) => `${format.number(position)} از ${format.number(count)}`,
                search: 'جست‌وجو',
                searchPlaceholder: 'برای جست‌وجو بنویسید',
                filter: 'فیلتر',
                clearSearch: 'پاک کردن جست‌وجو',
                noResults: 'نتیجه‌ای یافت نشد',
                results: (count, format) => format.count(count, { other: 'نتیجه' }),
                actions: 'عملیات',
                scrollToEnd: 'رفتن به پایان',
                details: 'جزئیات',
                success: 'موفق',
                warning: 'هشدار',
                danger: 'خطا',
            },
        },
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { LocaleProvider, type Localized };
