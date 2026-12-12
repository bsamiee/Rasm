import { Locale } from '@rasm/format/locale';
import { Array, Option, pipe, Record, Schema, String } from 'effect';
import { Html } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

type Count = (count: string) => string;

type Plural = Partial<Record.ReadonlyRecord<Exclude<Intl.LDMLPluralRule, 'other'>, Count>> & { readonly other: Count };

type Message = string | Plural | { template(values: object): string }['template'];

type Shape<Table> = { readonly [Key in keyof Table]: Table[Key] extends string ? string : Table[Key] extends Plural ? Plural : Table[Key] };

type Value = string | number | readonly string[];

type Resolve<M> = M extends string ? string : M extends (values: infer Values) => string ? (values: { readonly [Key in keyof Values]: Value }) => string : (count: number) => string;

type Messages<Table> = { readonly [Key in keyof Table]: Resolve<Table[Key]> };

type Labelled = Record.ReadonlyRecord<'label', string>;

type Placed = Record.ReadonlyRecord<'label' | 'position' | 'count', string>;

// --- [OPERATIONS] ----------------------------------------------------------------------

function make<const Table extends Record.ReadonlyRecord<string, Message>>(source: string, row: Table, translations: Record.ReadonlyRecord<string, Shape<NoInfer<Table>>>): (locale?: Intl.Locale) => Messages<Table>;
function make(source: string, row: Record.ReadonlyRecord<string, Message>, translations: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, Message>>): (locale?: Intl.Locale) => Record.ReadonlyRecord<string, string | ((values: Record.ReadonlyRecord<string, Value>) => string) | ((count: number) => string)> {
    const fallback = { locale: new Intl.Locale(source), row };
    const rows = Record.mapKeys(translations, (tag) => new Intl.Locale(tag).baseName);
    const cache = new Map<string, Record.ReadonlyRecord<string, string | ((values: Record.ReadonlyRecord<string, Value>) => string) | ((count: number) => string)>>();
    return (locale = fallback.locale) => {
        const cached = cache.get(locale.baseName);
        if (cached !== undefined) {
            return cached;
        }
        const matched = pipe(
            [locale.baseName, locale.maximize().baseName],
            Array.flatMap((tag) => {
                const [language, ...subtags] = String.split(tag, '-');
                return Array.reverse(Array.scan(subtags, language, (prefix, subtag) => `${prefix}-${subtag}`));
            }),
            Array.findFirst((tag) => Option.map(Record.get(rows, tag), (translation) => ({ locale, row: translation }))),
            Option.getOrElse(() => fallback),
        );
        const number = new Intl.NumberFormat(matched.locale);
        const plural = new Intl.PluralRules(matched.locale);
        const list = new Intl.ListFormat(matched.locale, { type: 'conjunction' });
        const built = Record.map(matched.row, (message) => {
            if (typeof message === 'string') {
                return message;
            }
            if (typeof message === 'function') {
                return (values: Record.ReadonlyRecord<string, Value>) =>
                    message(
                        Record.map(values, (value) => {
                            if (typeof value === 'number') {
                                return number.format(value);
                            }
                            return typeof value === 'string' ? value : list.format(value);
                        }),
                    );
            }
            return (count: number) => (message[plural.select(count)] ?? message.other)(number.format(count));
        });
        cache.set(locale.baseName, built);
        return built;
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Messages = {
    make,
    Locale: Html.component({
        name: 'Locale',
        props: Schema.Struct({ locale: Locale }),
        model: Schema.Null,
        message: Schema.Never,
        shares: { value: ({ props }) => props.locale, schema: Locale },
    }).make({
        init: () => null,
        update: ($) => $.model,
        parts: ({ props: { locale } }) => ({ lang: locale.baseName, dir: locale.getTextInfo().direction }),
    }),
    builtin: make(
        'en',
        {
            problem: 'There is a problem',
            pathSeparator: ' › ',
            issue: ({ path, message }: Record.ReadonlyRecord<'path' | 'message', string>) => `${path} · ${message}`,
            close: 'Close',
            select: ({ label }: Labelled) => `Select ${label}`,
            reorder: ({ label }: Labelled) => `Reorder ${label}`,
            moveUp: 'Move up',
            moveDown: 'Move down',
            moveLeft: 'Move left',
            moveRight: 'Move right',
            moveTo: 'Move to position',
            selected: { other: (count) => `${count} selected` },
            PickedUp: ({ label, position, count }: Placed) => `${label} picked up, position ${position} of ${count}. Use arrow keys to move, press again to drop, or Escape to cancel.`,
            Moved: ({ label, position, count }: Placed) => `${label} moved to position ${position} of ${count}.`,
            Dropped: ({ label, position, count }: Placed) => `${label} dropped at position ${position} of ${count}.`,
            Cancelled: ({ label, position, count }: Placed) => `${label} move canceled, position ${position} of ${count}.`,
            skip: 'Skip to content',
            sections: 'On this page',
            carousel: 'carousel',
            slide: 'slide',
            previous: 'Previous slide',
            next: 'Next slide',
            position: ({ position, count }: Record.ReadonlyRecord<'position' | 'count', string>) => `${position} of ${count}`,
            zoom: 'Zoom',
            zoomIn: 'Zoom in',
            zoomOut: 'Zoom out',
            zoomReset: 'Reset zoom',
            search: 'Search',
            searchPlaceholder: 'Type to search',
            filter: 'Filter',
            clearSearch: 'Clear search',
            noResults: 'No results',
            results: { one: (count) => `${count} result`, other: (count) => `${count} results` },
            actions: 'Actions',
            previousItems: 'Previous items',
            nextItems: 'Next items',
        },
        {
            fa: {
                problem: 'مشکلی پیش آمده است',
                pathSeparator: ' › ',
                issue: ({ path, message }) => `${path}: ${message}`,
                close: 'بستن',
                select: ({ label }) => `انتخاب ${label}`,
                reorder: ({ label }) => `تغییر ترتیب ${label}`,
                moveUp: 'انتقال به بالا',
                moveDown: 'انتقال به پایین',
                moveLeft: 'انتقال به چپ',
                moveRight: 'انتقال به راست',
                moveTo: 'انتقال به جایگاه',
                selected: { other: (count) => `${count} مورد انتخاب شد` },
                PickedUp: ({ label, position, count }) => `${label} برداشته شد، جایگاه ${position} از ${count}. با کلیدهای جهت‌نما جابه‌جا کنید، برای رها کردن دوباره فشار دهید، یا برای لغو Escape را بزنید.`,
                Moved: ({ label, position, count }) => `${label} به جایگاه ${position} از ${count} منتقل شد.`,
                Dropped: ({ label, position, count }) => `${label} در جایگاه ${position} از ${count} رها شد.`,
                Cancelled: ({ label, position, count }) => `جابه‌جایی ${label} لغو شد، جایگاه ${position} از ${count}.`,
                skip: 'رفتن به محتوا',
                sections: 'در این صفحه',
                carousel: 'نمایش اسلاید',
                slide: 'اسلاید',
                previous: 'اسلاید قبلی',
                next: 'اسلاید بعدی',
                position: ({ position, count }) => `${position} از ${count}`,
                zoom: 'بزرگ‌نمایی',
                zoomIn: 'بزرگ‌نمایی بیشتر',
                zoomOut: 'کوچک‌نمایی',
                zoomReset: 'بازنشانی بزرگ‌نمایی',
                search: 'جست‌وجو',
                searchPlaceholder: 'برای جست‌وجو بنویسید',
                filter: 'فیلتر',
                clearSearch: 'پاک کردن جست‌وجو',
                noResults: 'نتیجه‌ای یافت نشد',
                results: { other: (count) => `${count} نتیجه` },
                actions: 'عملیات',
                previousItems: 'موارد قبلی',
                nextItems: 'موارد بعدی',
            },
            ar: {
                problem: 'توجد مشكلة',
                pathSeparator: ' › ',
                issue: ({ path, message }) => `${path}: ${message}`,
                close: 'إغلاق',
                select: ({ label }) => `تحديد ${label}`,
                reorder: ({ label }) => `إعادة ترتيب ${label}`,
                moveUp: 'نقل لأعلى',
                moveDown: 'نقل لأسفل',
                moveLeft: 'نقل لليسار',
                moveRight: 'نقل لليمين',
                moveTo: 'نقل إلى الموضع',
                selected: {
                    zero: () => 'لم يُحدَّد أي عنصر',
                    one: () => 'عنصر واحد محدد',
                    two: () => 'عنصران محددان',
                    few: (count) => `${count} عناصر محددة`,
                    many: (count) => `${count} عنصرًا محددًا`,
                    other: (count) => `${count} عنصر محدد`,
                },
                PickedUp: ({ label, position, count }) => `تم التقاط ${label}، الموضع ${position} من ${count}. استخدم مفاتيح الأسهم للنقل، واضغط مرة أخرى للإفلات، أو Escape للإلغاء.`,
                Moved: ({ label, position, count }) => `نُقل ${label} إلى الموضع ${position} من ${count}.`,
                Dropped: ({ label, position, count }) => `أُفلت ${label} في الموضع ${position} من ${count}.`,
                Cancelled: ({ label, position, count }) => `أُلغي نقل ${label}، الموضع ${position} من ${count}.`,
                skip: 'تخطَّ إلى المحتوى',
                sections: 'في هذه الصفحة',
                carousel: 'عرض شرائح',
                slide: 'شريحة',
                previous: 'الشريحة السابقة',
                next: 'الشريحة التالية',
                position: ({ position, count }) => `${position} من ${count}`,
                zoom: 'التكبير',
                zoomIn: 'تكبير',
                zoomOut: 'تصغير',
                zoomReset: 'إعادة ضبط التكبير',
                search: 'بحث',
                searchPlaceholder: 'اكتب للبحث',
                filter: 'تصفية',
                clearSearch: 'مسح البحث',
                noResults: 'لا توجد نتائج',
                results: {
                    zero: () => 'لا توجد نتائج',
                    one: () => 'نتيجة واحدة',
                    two: () => 'نتيجتان',
                    few: (count) => `${count} نتائج`,
                    many: (count) => `${count} نتيجة`,
                    other: (count) => `${count} نتيجة`,
                },
                actions: 'إجراءات',
                previousItems: 'العناصر السابقة',
                nextItems: 'العناصر التالية',
            },
        },
    ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Messages };
