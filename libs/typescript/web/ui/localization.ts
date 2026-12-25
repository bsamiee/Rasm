import type { Format } from '@rasm/intl/format';
import { Locale } from '@rasm/intl/locale';
import { LocaleKey } from '@rasm/intl/locale-key';
import { translate } from '@rasm/intl/translate';
import { Schema } from 'effect';
import type { Component } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { DirectionProvider } from 'effect/ui/kit';

// --- [VALUES] --------------------------------------------------------------------------

const reads = { locale: { provider: LocaleKey, optional: true } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Localized<Msg> extends Html.H<Msg>, Component.SharedHelpers<typeof reads> {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const LocaleProvider = Object.assign(
    Html.component({ name: 'Locale', props: Schema.Struct({ locale: Locale }), model: Schema.Null, message: Schema.Never, shares: { key: LocaleKey, value: ({ props }) => props.locale, schema: Locale } }).make({
        init: () => null,
        update: ($) => $.model,
        parts: (p) => p.child(DirectionProvider, { props: { direction: Locale.directionOf(p.props.locale) }, parts: ({ direction }) => ({ lang: p.props.locale.baseName, dir: direction }) }),
    }),
    {
        reads,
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
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { LocaleProvider, type Localized };
