import { Locale } from '@rasm/format/locale';
import { Array, Match, Option, pipe, Record, Schema, String, Struct } from 'effect';
import { Html } from 'effect/ui/html';
import { DirectionProvider } from 'effect/ui/kit';

// --- [TYPES] ---------------------------------------------------------------------------

type Plural = Partial<Record.ReadonlyRecord<Exclude<Intl.LDMLPluralRule, 'other'>, (count: string) => string>> & { readonly other: (count: string) => string };

type Message = string | Plural | { template(values: Record.ReadonlyRecord<string, string>): string }['template'];

type Shape<T> = { readonly [K in keyof T]: T[K] extends string ? string : T[K] extends Plural ? Plural : T[K] };

type ResolvedEntry<M> = M extends string ? string : M extends (values: infer Values) => string ? (values: { readonly [Key in keyof Values]: string | number | readonly string[] }) => string : (count: number) => string;

interface Resolved extends Struct.Lambda {
    <M extends Message>(message: M): ResolvedEntry<M>;
    readonly '~lambda.out': ResolvedEntry<this['~lambda.in']>;
}

interface At<I extends 0 | 1 | 2> extends Struct.Lambda {
    <T extends readonly [Message, Message, Message]>(t: T): T[I];
    readonly '~lambda.out': this['~lambda.in'] extends readonly [Message, Message, Message] ? this['~lambda.in'][I] : never;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CACHE_LIMIT = 64;

const BUILTIN = {
    problem: ['There is a problem', 'مشکلی پیش آمده است', 'توجد مشكلة'],
    pathSeparator: [' › ', ' › ', ' › '],
    close: ['Close', 'بستن', 'إغلاق'],
    skip: ['Skip to content', 'رفتن به محتوا', 'تخطَّ إلى المحتوى'],
    sections: ['On this page', 'در این صفحه', 'في هذه الصفحة'],
    carousel: ['carousel', 'نمایش اسلاید', 'عرض شرائح'],
    slide: ['slide', 'اسلاید', 'شريحة'],
    previous: ['Previous slide', 'اسلاید قبلی', 'الشريحة السابقة'],
    next: ['Next slide', 'اسلاید بعدی', 'الشريحة التالية'],
    moveUp: ['Move up', 'انتقال به بالا', 'نقل لأعلى'],
    moveDown: ['Move down', 'انتقال به پایین', 'نقل لأسفل'],
    moveLeft: ['Move left', 'انتقال به چپ', 'نقل لليسار'],
    moveRight: ['Move right', 'انتقال به راست', 'نقل لليمين'],
    moveTo: ['Move to position', 'انتقال به جایگاه', 'نقل إلى الموضع'],
    actions: ['Actions', 'عملیات', 'إجراءات'],
    previousItems: ['Previous items', 'موارد قبلی', 'العناصر السابقة'],
    nextItems: ['Next items', 'موارد بعدی', 'العناصر التالية'],
    zoom: ['Zoom', 'بزرگ‌نمایی', 'التكبير'],
    zoomIn: ['Zoom in', 'بزرگ‌نمایی بیشتر', 'تكبير'],
    zoomOut: ['Zoom out', 'کوچک‌نمایی', 'تصغير'],
    zoomReset: ['Reset zoom', 'بازنشانی بزرگ‌نمایی', 'إعادة ضبط التكبير'],
    search: ['Search', 'جست‌وجو', 'بحث'],
    searchPlaceholder: ['Type to search', 'برای جست‌وجو بنویسید', 'اكتب للبحث'],
    filter: ['Filter', 'فیلتر', 'تصفية'],
    clearSearch: ['Clear search', 'پاک کردن جست‌وجو', 'مسح البحث'],
    noResults: ['No results', 'نتیجه‌ای یافت نشد', 'لا توجد نتائج'],
    issue: [({ path, message }: { readonly path: string; readonly message: string }) => `${path} · ${message}`, ({ path, message }: { readonly path: string; readonly message: string }) => `${path}: ${message}`, ({ path, message }: { readonly path: string; readonly message: string }) => `${path}: ${message}`],
    select: [({ label }: { readonly label: string }) => `Select ${label}`, ({ label }: { readonly label: string }) => `انتخاب ${label}`, ({ label }: { readonly label: string }) => `تحديد ${label}`],
    reorder: [({ label }: { readonly label: string }) => `Reorder ${label}`, ({ label }: { readonly label: string }) => `تغییر ترتیب ${label}`, ({ label }: { readonly label: string }) => `إعادة ترتيب ${label}`],
    position: [
        ({ position, count }: { readonly position: string; readonly count: string }) => `${position} of ${count}`,
        ({ position, count }: { readonly position: string; readonly count: string }) => `${position} از ${count}`,
        ({ position, count }: { readonly position: string; readonly count: string }) => `${position} من ${count}`,
    ],
    selected: [{ other: (c: string) => `${c} selected` }, { other: (c: string) => `${c} مورد انتخاب شد` }, { zero: () => 'لم يُحدَّد أي عنصر', one: () => 'عنصر واحد محدد', two: () => 'عنصران محددان', few: (c: string) => `${c} عناصر محددة`, many: (c: string) => `${c} عنصرًا محددًا`, other: (c: string) => `${c} عنصر محدد` }],
    results: [{ one: (c: string) => `${c} result`, other: (c: string) => `${c} results` }, { other: (c: string) => `${c} نتیجه` }, { zero: () => 'لا توجد نتائج', one: () => 'نتيجة واحدة', two: () => 'نتيجتان', few: (c: string) => `${c} نتائج`, many: (c: string) => `${c} نتيجة`, other: (c: string) => `${c} نتيجة` }],
    PickedUp: [
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `${label} picked up, position ${position} of ${count}. Use arrow keys to move, press again to drop, or Escape to cancel.`,
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `${label} برداشته شد، جایگاه ${position} از ${count}. با کلیدهای جهت‌نما جابه‌جا کنید، برای رها کردن دوباره فشار دهید، یا برای لغو Escape را بزنید.`,
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `تم التقاط ${label}، الموضع ${position} من ${count}. استخدم مفاتيح الأسهم للنقل، واضغط مرة أخرى للإفلات، أو Escape للإلغاء.`,
    ],
    Moved: [
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `${label} moved to position ${position} of ${count}.`,
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `${label} به جایگاه ${position} از ${count} منتقل شد.`,
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `نُقل ${label} إلى الموضع ${position} من ${count}.`,
    ],
    Dropped: [
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `${label} dropped at position ${position} of ${count}.`,
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `${label} در جایگاه ${position} از ${count} رها شد.`,
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `أُفلت ${label} في الموضع ${position} من ${count}.`,
    ],
    Cancelled: [
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `${label} move canceled, position ${position} of ${count}.`,
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `جابه‌جایی ${label} لغو شد، جایگاه ${position} از ${count}.`,
        ({ label, position, count }: { readonly label: string; readonly position: string; readonly count: string }) => `أُلغي نقل ${label}، الموضع ${position} من ${count}.`,
    ],
} as const satisfies Record.ReadonlyRecord<string, readonly [Message, Message, Message]>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const pick = <I extends 0 | 1 | 2>(index: I) => Struct.lambda<At<I>>((tuple) => tuple[index]);

const formatValue = Match.type<string | number | readonly string[]>().pipe(
    Match.when(Match.number, (value) => (formatters: { readonly number: Intl.NumberFormat; readonly list: Intl.ListFormat }) => formatters.number.format(value)),
    Match.when(Match.string, (text) => () => text),
    Match.orElse((value) => (formatters: { readonly number: Intl.NumberFormat; readonly list: Intl.ListFormat }) => formatters.list.format(value)),
);

const resolveEntry = Match.type<Message>().pipe(
    Match.when(Match.string, (text) => () => text),
    Match.when(
        (entry: Message): entry is (values: Record.ReadonlyRecord<string, string>) => string => typeof entry === 'function',
        (template) => (formatters: { readonly number: Intl.NumberFormat; readonly plural: Intl.PluralRules; readonly list: Intl.ListFormat }) => (values: Record.ReadonlyRecord<string, string | number | readonly string[]>) => template(Record.map(values, (value) => formatValue(value)(formatters))),
    ),
    Match.orElse((plural) => (formatters: { readonly number: Intl.NumberFormat; readonly plural: Intl.PluralRules; readonly list: Intl.ListFormat }) => (count: number) => (plural[formatters.plural.select(count)] ?? plural.other)(formatters.number.format(count))),
);

const boundedCache = <K, V>(limit: number, compute: (key: K) => V) => {
    const entries = new Map<K, V>();
    return (key: K): V =>
        Option.getOrElse(Option.fromUndefinedOr(entries.get(key)), () => {
            const oldest = entries.size >= limit ? entries.keys().next() : undefined;
            if (oldest !== undefined && oldest.done !== true) {
                entries.delete(oldest.value);
            }
            const value = compute(key);
            entries.set(key, value);
            return value;
        });
};

const make = <const Table extends Record.ReadonlyRecord<string, Message>>(source: string, row: Table, translations: Record.ReadonlyRecord<string, Shape<NoInfer<Table>>>) => {
    const fallback = { locale: new Intl.Locale(source), row };
    const rows = Record.mapKeys(translations, (tag) => new Intl.Locale(tag).baseName);
    const resolveFor = boundedCache<string, { readonly [K in keyof Table]: ResolvedEntry<Table[K]> } | { readonly [K in keyof Table]: ResolvedEntry<Shape<Table>[K]> }>(CACHE_LIMIT, (baseName) => {
        const locale = new Intl.Locale(baseName);
        const matched = pipe(
            [locale.baseName, locale.maximize().baseName],
            Array.flatMap((tag) => {
                const [language, ...subtags] = String.split(tag, '-');
                return Array.reverse(Array.scan(subtags, language, (prefix, subtag) => `${prefix}-${subtag}`));
            }),
            Array.findFirst((tag) => Option.map(Record.get(rows, tag), (translation) => ({ locale, row: translation }))),
            Option.getOrElse(() => fallback),
        );
        const formatters = {
            number: new Intl.NumberFormat(matched.locale),
            plural: new Intl.PluralRules(matched.locale),
            list: new Intl.ListFormat(matched.locale, { type: 'conjunction' }),
        };
        const resolve = Struct.lambda<Resolved>((message: Message) => resolveEntry(message)(formatters));
        return Struct.map(matched.row, resolve);
    });
    return (locale = fallback.locale) => resolveFor(locale.baseName);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Messages = {
    make,
    direction: (reads: { readonly direction?: { readonly direction: 'ltr' | 'rtl' } | undefined; readonly locale?: Intl.Locale | undefined }): 'ltr' | 'rtl' => reads.direction?.direction ?? reads.locale?.getTextInfo().direction ?? 'ltr',
    Locale: Html.component({ name: 'Locale', props: Schema.Struct({ locale: Locale }), model: Schema.Null, message: Schema.Never, shares: { value: ({ props }) => props.locale, schema: Locale } }).make({
        init: () => null,
        update: ($) => $.model,
        parts: (p) => p.child(DirectionProvider, { props: { direction: p.props.locale.getTextInfo().direction }, parts: ({ direction }) => ({ lang: p.props.locale.baseName, dir: direction }) }),
    }),
    builtin: make('en', Struct.map(BUILTIN, pick(0)), { fa: Struct.map(BUILTIN, pick(1)), ar: Struct.map(BUILTIN, pick(2)) }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Messages };
