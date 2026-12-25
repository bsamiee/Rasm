import { Format } from '@rasm/intl/format';
import { Locale } from '@rasm/intl/locale';
import { translate } from '@rasm/intl/translate';
import { RecordFields } from '@rasm/records/fields';
import { RecordQuery } from '@rasm/records/query';
import { SearchMatcher } from '@rasm/search/matcher';
import { DragDrop } from '@rasm/web-interaction/drag/drop';
import { DragPlacement } from '@rasm/web-interaction/drag/placement';
import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { FollowEnd } from '@rasm/web-interaction/scroll/follow-end';
import { ListSelection } from '@rasm/web-interaction/selection/list';
import { Array, DateTime, Equal, Function, Hash, HashSet, MutableRef, Number, type Optic, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, UndefinedOr } from 'effect';
import { Command, Mount, type Query, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand, HtmlMount } from 'effect/ui/html';
import { CollectionQuery } from '#/collections/query';
import { QueryKey } from '#/collections/query-key';
import { decorate, type StyleOptions } from '#/decorate';
import { LocaleProvider, type Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const containerTags = ['div', 'ol', 'section', 'table', 'tbody', 'ul'] as const;

const rowTags = ['article', 'div', 'li', 'tr'] as const;

const triggerTags = ['a', 'button', 'div', 'th'] as const;

const treeIndent = 24;

const averageRowsPerChunk = 17;

const choosableRoles: ReadonlySet<string> = new Set(['option', 'row']);

const SearchRef = Html.ref('CollectionSearch', 'input');

// --- [TYPES] ---------------------------------------------------------------------------

type Values = Record.ReadonlyRecord<string, unknown>;

const Roles = Schema.Struct({
    root: Schema.Literals(['application', 'grid', 'group', 'list', 'listbox', 'region', 'table', 'treegrid']),
    list: Schema.optionalKey(Schema.Literals(['cell', 'gridcell', 'group', 'list', 'rowgroup'])),
    row: Schema.Literals(['group', 'listitem', 'option', 'row']),
    cell: Schema.optionalKey(Schema.Literals(['cell', 'gridcell'])),
});

interface CollectionRow<Item> {
    readonly id: string;
    readonly item: Item;
    readonly list: string;
    readonly depth: number;
    readonly position: number;
    readonly count: number;
    readonly expanded: boolean | null;
    readonly selected: boolean;
    readonly disabled: boolean | string;
}

interface CollectionChunk<Item> {
    readonly id: string;
    readonly rows: Array.NonEmptyReadonlyArray<CollectionRow<Item>>;
}

interface CollectionList<Item> {
    readonly id: string;
    readonly title: string | null;
    readonly count: number;
    readonly collapsed: boolean;
    readonly rows: readonly CollectionRow<Item>[];
}

interface CollectionParts<Item, Msg, R = never> {
    readonly label: string;
    readonly query: CollectionQuery;
    readonly fields: RecordFields<Values>;
    readonly title: string;
    readonly lists: readonly CollectionList<Item>[];
    readonly rows: readonly CollectionRow<Item>[];
    readonly current: string | null;
    readonly isInteractive: boolean;
    readonly isSelectable: boolean;
    readonly root: View.Part<(typeof containerTags)[number], []>;
    readonly list: View.Part<(typeof containerTags)[number], [id: string]>;
    readonly chunks: (rows: readonly CollectionRow<Item>[]) => readonly CollectionChunk<Item>[];
    readonly chunk: View.Part<(typeof containerTags)[number], [chunk: CollectionChunk<Item>]>;
    readonly row: View.Part<(typeof rowTags)[number], [id: string]>;
    readonly cell: View.Part<string, []>;
    readonly expandButton: View.Part<'button', [id: string]>;
    readonly checkbox: View.Part<'button', [ids: readonly string[], label: string]>;
    readonly rowTrigger: View.Part<(typeof triggerTags)[number], [id: string]>;
    readonly queryTrigger: View.Part<(typeof triggerTags)[number], [query: CollectionQuery]>;
    readonly queryMount: View.Part<(typeof triggerTags)[number], [changes: Mount.Issued<CollectionQuery, never, HTMLElement, never>]>;
    readonly controls: (id: string) => View.Input<Msg>;
    readonly item: (id: string) => View.Input<Msg, R>;
    readonly text: (id: string, field: string) => View.Input<Msg>;
}

interface CollectionLayout<Item, Msg, R = never> {
    readonly roles: typeof Roles.Type;
    readonly isEmptyVisible?: boolean;
    readonly axis?: 'inline' | 'block' | undefined;
    readonly labelList?: (id: string, locale: Intl.Locale) => string;
    readonly draw: (h: Localized<Msg>, collection: CollectionParts<Item, Msg, R>) => View.Input<Msg, R>;
}

interface FieldTexts<A> {
    readonly title?: string;
    readonly description?: string;
    readonly options?: Record.ReadonlyRecord<string, string>;
    format?(value: Exclude<A, null | undefined>, format: Format): string;
}

interface CollectionSelection<Item> {
    readonly ids: ReadonlySet<string>;
    readonly except: CollectionQuery | null;
    readonly count: number | null;
    readonly rows: readonly Item[];
}

interface CollectionMove<Item> {
    readonly ids: readonly string[];
    readonly from: string | null;
    readonly list: string;
    readonly before: string | null;
    readonly items: readonly Item[];
}

type CanDrop<Item> = (item: Item, destination: { readonly list: string }) => boolean | string;

interface CollectionOptions<Item, Name extends string, Msg, R, E> extends StyleOptions {
    readonly key?: string;
    readonly label: string;
    readonly items: readonly Item[] | { readonly rows: readonly Item[]; readonly total: number | null };
    readonly item?: (item: Item, text: (field: Name) => View.Input<Msg>) => View.Input<Msg, R>;
    readonly lanes?: number;
    readonly groups?: 'stacked' | 'beside';
    readonly capacity?: number | Record.ReadonlyRecord<string, number>;
    readonly layout?: CollectionLayout<Item, Msg, NoInfer<R>>;
    readonly anchor?: 'end';
    readonly search?: string;
    readonly filters?: (h: Localized<Msg>, options: { readonly schema: { readonly fields: Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>> }; readonly fields: RecordFields<Values>; readonly query: CollectionQuery }) => View.Input<Msg, R>;
    readonly more?: Query.More<E>;
    readonly onEnd?: Msg;
    readonly actions?: (h: Localized<Msg>, selection: CollectionSelection<Item>) => View.Input<Msg, R>;
    readonly query?: CollectionQuery;
    readonly onQuery?: (query: CollectionQuery) => Msg;
    readonly selected?: ReadonlySet<string>;
    readonly onSelect?: (selection: CollectionSelection<Item>) => Msg;
    readonly itemAction?: (item: Item) => { readonly href: string } | { readonly message: Msg };
    readonly dragType?: string;
    readonly accept?: readonly string[];
    readonly canDrop?: CanDrop<Item>;
    readonly onMove?: (move: CollectionMove<Item>) => Msg;
    readonly current?: string;
    readonly onCurrent?: (id: string) => Msg;
    readonly empty?: { readonly label: string; readonly description?: string; readonly trailing?: View.Input<Msg, R> };
}

interface Entry<Item> {
    readonly id: string;
    readonly item: Item;
    readonly list: string;
    readonly depth: number;
    readonly index: number;
    readonly isBranch: boolean;
}

type VisibleRow<Item> = Omit<CollectionRow<Item>, 'selected' | 'disabled'>;

interface Source<Item> {
    readonly items: readonly Item[];
    readonly total: number | null | undefined;
}

interface Arrangement<Item> {
    readonly query: CollectionQuery;
    readonly lists: readonly (Omit<CollectionList<Item>, 'rows'> & { readonly rows: readonly VisibleRow<Item>[] })[];
    readonly rows: readonly VisibleRow<Item>[];
    readonly entriesById: ReadonlyMap<string, Entry<Item>>;
    readonly idsByList: Record.ReadonlyRecord<string, readonly string[]>;
    readonly total: number | null;
    readonly isFiltered: boolean;
    readonly listAncestors: (id: string) => readonly string[];
    readonly findPage: (id: string) => number | null;
    readonly findRanges: (id: string, field: string) => Iterable<readonly [start: number, end: number]>;
}

const Refused = Schema.Array(Schema.Struct({ place: DragPlacement.Place, refusal: DragPlacement.Refusal }));

const Drag = Schema.Struct({ step: Schema.Literals(['lifted', 'moved', 'refused', 'dropped', 'cancelled']), ids: Schema.Array(Schema.String), list: Schema.String, position: Schema.Int, count: Schema.Int, refusal: Schema.UndefinedOr(DragPlacement.Refusal), origin: Schema.UndefinedOr(DragPlacement.Place) });

const State = Schema.Struct({ query: CollectionQuery, selection: ListSelection, isAllMatching: Schema.Boolean, current: Schema.NullOr(Schema.String), focus: Schema.Struct({ id: Schema.UndefinedOr(Schema.String), request: Schema.Int }), drag: Schema.UndefinedOr(Drag), refused: Refused, followsEnd: Schema.Boolean });

const Message = UiSchema.TaggedEnum({
    Queried: { query: CollectionQuery },
    ClearedFilters: {},
    Reconciled: { previous: Schema.Array(Schema.String) },
    Moved: { id: Schema.String, shift: Schema.Boolean, keepSelection: Schema.Boolean },
    Pressed: { id: Schema.String, shift: Schema.Boolean, ctrl: Schema.Boolean, meta: Schema.Boolean, pointerType: Schema.String },
    Picked: { id: Schema.String },
    Selected: { event: ListSelection.Event },
    SelectedResults: { isAllMatching: Schema.Boolean },
    RequestedFocus: { id: Schema.String },
    ChangedCurrent: { id: Schema.String },
    ChangedEndVisibility: { isVisible: Schema.Boolean },
    Dragged: { event: DragDrop.Event },
    MovedSelection: { index: Schema.Int },
    FollowChanged: { followsEnd: Schema.Boolean },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

interface Moving {
    readonly labels: readonly string[];
    readonly place: string;
}

const texts = translate(
    'en',
    {
        none: 'None',
        yes: 'Yes',
        no: 'No',
        select: ({ label }: { readonly label: string }) => `Select ${label}`,
        selectAll: 'Select all',
        selectResults: (count: number, format: Format) => `Select all ${format.count(count, { one: 'result', other: 'results' })}`,
        selected: (count: number, format: Format) => `${format.number(count)} selected`,
        hidden: (count: number, format: Format) => `${format.number(count)} hidden`,
        clear: 'Clear selection',
        expand: ({ label }: { readonly label: string }) => `Open ${label}`,
        collapse: ({ label }: { readonly label: string }) => `Close ${label}`,
        full: ({ count, capacity }: { readonly count: number; readonly capacity: number }, format: Format) => `${format.number(count)} of ${format.number(capacity)}`,
        loading: 'Loading more',
        failed: 'More could not be loaded',
        retry: 'Try again',
        empty: 'Nothing here yet',
        clearFilters: 'Clear search and filters',
        move: ({ label }: { readonly label: string }) => `Move ${label}`,
        moveEarlier: 'Move earlier',
        moveLater: 'Move later',
        moveTo: 'Move to position',
        position: ({ list, position, count }: { readonly list: string; readonly position: number; readonly count: number }, format: Format) => `${list === '' ? '' : `${list}, `}position ${format.number(position)} of ${format.number(count)}`,
        lifted: ({ labels, place }: Moving, format: Format) => `${format.list(labels)} picked up, ${place}. Use arrow keys to move, press again to drop, or Escape to cancel.`,
        moved: ({ labels, place }: Moving, format: Format) => `${format.list(labels)} moved to ${place}.`,
        dropped: ({ labels, place }: Moving, format: Format) => `${format.list(labels)} dropped at ${place}.`,
        rows: (count: number, format: Format) => format.count(count, { one: 'row', other: 'rows' }),
        cancelled: ({ labels }: Moving, format: Format) => `${format.list(labels)} move canceled.`,
        refused: ({ labels, list }: { readonly labels: readonly string[]; readonly list: string }, format: Format) => `${format.list(labels)} cannot go ${list === '' ? 'there' : `to ${list}`}.`,
    },
    {
        ar: {
            none: 'بلا قيمة',
            yes: 'نعم',
            no: 'لا',
            select: ({ label }) => `تحديد ${label}`,
            selectAll: 'تحديد الكل',
            selectResults: (count, format) => `تحديد كل النتائج (${format.number(count)})`,
            selected: (count, format) => format.plural(count, { zero: 'لم يُحدَّد أي عنصر', one: 'عنصر واحد محدد', two: 'عنصران محددان', few: `${format.number(count)} عناصر محددة`, many: `${format.number(count)} عنصرًا محددًا`, other: `${format.number(count)} عنصر محدد` }),
            hidden: (count, format) => format.plural(count, { zero: 'لا شيء مخفي', one: 'عنصر واحد مخفي', two: 'عنصران مخفيان', few: `${format.number(count)} عناصر مخفية`, many: `${format.number(count)} عنصرًا مخفيًا`, other: `${format.number(count)} عنصر مخفي` }),
            clear: 'مسح التحديد',
            expand: ({ label }) => `فتح ${label}`,
            collapse: ({ label }) => `إغلاق ${label}`,
            full: ({ count, capacity }, format) => `${format.number(count)} من ${format.number(capacity)}`,
            loading: 'جارٍ تحميل المزيد',
            failed: 'تعذّر تحميل المزيد',
            retry: 'إعادة المحاولة',
            empty: 'لا يوجد شيء هنا بعد',
            clearFilters: 'مسح البحث وعوامل التصفية',
            move: ({ label }) => `نقل ${label}`,
            moveEarlier: 'نقل إلى الأمام',
            moveLater: 'نقل إلى الخلف',
            moveTo: 'نقل إلى الموضع',
            position: ({ list, position, count }, format) => `${list === '' ? '' : `${list}، `}الموضع ${format.number(position)} من ${format.number(count)}`,
            lifted: ({ labels, place }, format) => `تم التقاط ${format.list(labels)}، ${place}. استخدم مفاتيح الأسهم للنقل، واضغط مرة أخرى للإفلات، أو Escape للإلغاء.`,
            moved: ({ labels, place }, format) => `نُقل ${format.list(labels)} إلى ${place}.`,
            dropped: ({ labels, place }, format) => `أُفلت ${format.list(labels)} في ${place}.`,
            rows: (count, format) => format.plural(count, { zero: 'لا صفوف', one: 'صف واحد', two: 'صفان', few: `${format.number(count)} صفوف`, many: `${format.number(count)} صفًا`, other: `${format.number(count)} صف` }),
            cancelled: ({ labels }, format) => `أُلغي نقل ${format.list(labels)}.`,
            refused: ({ labels, list }, format) => `لا يمكن نقل ${format.list(labels)} إلى ${list === '' ? 'هناك' : list}.`,
        },
        fa: {
            none: 'بدون مقدار',
            yes: 'بله',
            no: 'خیر',
            select: ({ label }) => `انتخاب ${label}`,
            selectAll: 'انتخاب همه',
            selectResults: (count, format) => `انتخاب همهٔ ${format.number(count)} نتیجه`,
            selected: (count, format) => `${format.number(count)} مورد انتخاب شد`,
            hidden: (count, format) => `${format.number(count)} مورد پنهان`,
            clear: 'پاک کردن انتخاب',
            expand: ({ label }) => `باز کردن ${label}`,
            collapse: ({ label }) => `بستن ${label}`,
            full: ({ count, capacity }, format) => `${format.number(count)} از ${format.number(capacity)}`,
            loading: 'در حال بارگیری موارد بیشتر',
            failed: 'موارد بیشتر بارگیری نشد',
            retry: 'تلاش دوباره',
            empty: 'هنوز چیزی اینجا نیست',
            clearFilters: 'پاک کردن جست‌وجو و فیلترها',
            move: ({ label }) => `جابه‌جایی ${label}`,
            moveEarlier: 'انتقال به قبل',
            moveLater: 'انتقال به بعد',
            moveTo: 'انتقال به جایگاه',
            position: ({ list, position, count }, format) => `${list === '' ? '' : `${list}، `}جایگاه ${format.number(position)} از ${format.number(count)}`,
            lifted: ({ labels, place }, format) => `${format.list(labels)} برداشته شد، ${place}. با کلیدهای جهت‌نما جابه‌جا کنید، برای رها کردن دوباره فشار دهید، یا برای لغو Escape را بزنید.`,
            moved: ({ labels, place }, format) => `${format.list(labels)} به ${place} منتقل شد.`,
            dropped: ({ labels, place }, format) => `${format.list(labels)} در ${place} رها شد.`,
            rows: (count, format) => format.count(count, { other: 'ردیف' }),
            cancelled: ({ labels }, format) => `جابه‌جایی ${format.list(labels)} لغو شد.`,
            refused: ({ labels, list }, format) => `${format.list(labels)} را نمی‌توان به ${list === '' ? 'آنجا' : list} برد.`,
        },
    },
);

// --- [READING]

const toDateTime = (value: unknown): Option.Option<DateTime.DateTime> =>
    Option.map(DateTime.isDateTime(value) ? Option.some<DateTime.DateTime>(value) : Option.map(Option.liftPredicate(value, Predicate.isDate), DateTime.fromDateUnsafe), (dateTime) => (DateTime.isZoned(dateTime) ? dateTime : DateTime.setZone(dateTime, DateTime.zoneMakeLocal())));

const toPresent = (value: unknown): Option.Option<unknown> => Option.filter(Option.isOption(value) ? value : Option.fromNullishOr(value), (text) => text !== '');

const calendarUnits: Record.ReadonlyRecord<'day' | 'week' | 'month' | 'quarter' | 'year', { readonly start: (dateTime: DateTime.DateTime) => DateTime.DateTime; readonly title: (start: DateTime.DateTime, format: Format) => string }> = {
    day: { start: DateTime.startOf('day'), title: (start, format) => format.date(start, { dateStyle: 'full' }) },
    week: { start: DateTime.startOf('week'), title: (start, format) => format.dateRange(start, DateTime.add(start, { days: 6 }), { dateStyle: 'medium' }) },
    month: { start: DateTime.startOf('month'), title: (start, format) => format.date(start, { month: 'long', year: 'numeric' }) },
    quarter: { start: (dateTime) => DateTime.subtract(DateTime.startOf(dateTime, 'month'), { months: (DateTime.getPart(dateTime, 'month') - 1) % 3 }), title: (start, format) => format.dateRange(start, DateTime.add(start, { months: 2 }), { month: 'short', year: 'numeric' }) },
    year: { start: DateTime.startOf('year'), title: (start, format) => format.date(start, { year: 'numeric' }) },
};

const toBucket = (value: unknown, by: NonNullable<NonNullable<CollectionQuery['group']>['by']>, format: Format): Option.Option<{ readonly value: string; readonly title: string }> => {
    const span = Predicate.isNumber(by) ? undefined : calendarUnits[by];
    const dateBucket = Option.map(Option.all([toDateTime(value), Option.fromUndefinedOr(span)]), ([dateTime, { start, title }]) => ({ value: DateTime.formatIso(start(dateTime)), title: title(start(dateTime), format) }));
    const numberBucket = Option.map(Option.all([Option.liftPredicate(value, Predicate.isNumber), Option.liftPredicate(by, Predicate.isNumber)]), ([amount, size]) => {
        const low = Math.floor(amount / size) * size;
        return { value: `${low}`, title: format.numberRange(low, low + size) };
    });
    return Option.orElse(dateBucket, () => numberBucket);
};

const getCollator = Function.memoize((locale: Intl.Locale) => new Intl.Collator(locale, { numeric: true, sensitivity: 'base' }));

const searchable: ReadonlySet<string> = new Set(['Choice', 'Choices', 'Instant', 'Number', 'Text']);

const orderAbsentLast = <A>(order: Order.Order<A>, descending: boolean): Order.Order<Option.Option<A>> => Order.flip(Option.makeOrder(descending ? order : Order.flip(order)));

const startsChunk = ({ id }: { readonly id: string }): boolean => Hash.string(id) % averageRowsPerChunk === 0;

const chunkRows = <Item>(rows: readonly CollectionRow<Item>[]): readonly CollectionChunk<Item>[] =>
    Array.match(rows, { onEmpty: () => [], onNonEmpty: (present) => Array.groupWith(present, (row) => !startsChunk(row)).map((chunk) => ({ id: startsChunk(chunk[0]) ? `row:${chunk[0].id}` : `list:${chunk[0].list}`, rows: chunk })) });

const deriveRoles = (isInteractive: boolean, isTree: boolean): typeof Roles.Type => (isInteractive || isTree ? { root: isTree ? 'treegrid' : 'grid', list: 'rowgroup', row: 'row', cell: 'gridcell' } : { root: 'list', list: 'list', row: 'listitem' });

const Collection = {
    of: <const F extends Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>, Item = Schema.Struct.Type<F>>(
        schema: { readonly fields: F },
        {
            key,
            title,
            toRecord,
            fields: fieldOptions = {},
            children,
            disabled,
        }: {
            readonly key: (keyof F & string) | ((item: Item) => string);
            readonly title?: keyof F & string;
            readonly toRecord?: (item: Item) => Schema.Struct.Type<F>;
            readonly fields?: { readonly [K in keyof F]?: FieldTexts<Schema.Struct.Type<F>[K & keyof Schema.Struct.Type<F>]> };
            readonly children?: Optic.Optional<Item, readonly Item[]>;
            readonly disabled?: (item: Item) => boolean | string;
        },
    ) => {
        const record = RecordQuery<Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>>(schema);
        const readRequest = Schema.decodeUnknownSync(Schema.toCodecJson(record));
        const formats: Record.ReadonlyRecord<string, FieldTexts<unknown> | undefined> = fieldOptions;
        const fields: RecordFields<Values> = RecordFields<Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>>(schema, fieldOptions);
        const encoders = Record.map(fields, ({ text }) => Schema.encodeUnknownOption(text));
        const readValue = (item: Item, name: string): unknown => {
            const row: unknown = toRecord?.(item) ?? item;
            return Predicate.hasProperty(row, name) ? row[name] : undefined;
        };
        const encodeText = (item: Item, name: string) => Option.flatMap(toPresent(readValue(item, name)), (value) => encoders[name]?.(value) ?? Option.none());
        const readKey = (item: Item): string => (Predicate.isFunction(key) ? key(item) : Option.getOrElse(Option.filter(encodeText(item, key), Predicate.isString), () => ''));
        const formatField = (item: Item, name: string, messages: ReturnType<typeof texts>): string => {
            const format = Format.of(messages.locale);
            const control = fields[name]?.control;
            const titles = new Map(control !== undefined && 'options' in control ? control.options.map((option) => [option.value, option.title] as const) : []);
            const formatPresent = (value: unknown): string => {
                const text = Array.ensure(Option.getOrElse(encodeText(item, name), () => '')).filter(Predicate.isString);
                const plain = titles.size > 0 || text.length > 1 ? format.list(text.map((each) => titles.get(each) ?? each)) : (text[0] ?? '');
                const formattedDate = Option.match(toDateTime(value), { onNone: () => (Predicate.isBoolean(value) ? messages[value ? 'yes' : 'no'] : plain), onSome: (date) => format.date(date, { dateStyle: 'medium' }) });
                return Predicate.isNumber(value) && titles.size === 0 ? format.number(value) : formattedDate;
            };
            return Option.match(toPresent(readValue(item, name)), { onNone: () => '', onSome: (value) => formats[name]?.format?.(Predicate.isNotNullish(value) ? value : '', format) ?? formatPresent(value) });
        };
        const names = Record.keys(fields);
        const titleField = title ?? names.find((name) => fields[name]?.control._tag === 'Text' && name !== key) ?? names[0] ?? '';
        const getSearch = Function.memoize((messages: ReturnType<typeof texts>) =>
            new SearchMatcher({ locales: messages.locale }).rank<Item, string>({
                fields: Record.fromEntries(
                    names.filter((name) => Array.fromNullishOr(fields[name]?.control).some((control) => searchable.has(control._tag) && !('secret' in control && control.secret))).map((name) => [name, { value: (item: Item) => formatField(item, name, messages), weight: name === titleField ? 2 : 1 }] as const),
                ),
            }),
        );

        // --- [ARRANGING]

        const readChildren = (item: Item): Option.Option<readonly Item[]> => (children === undefined ? Option.none() : Result.getSuccess(children.getResult(item)));

        const flatten = (items: readonly Item[], list = '', depth = 0): readonly Entry<Item>[] =>
            items.flatMap((item, index) => {
                const id = readKey(item);
                const nested = readChildren(item);
                return [{ id, item, list, depth, index, isBranch: Option.isSome(nested) }, ...flatten(Option.getOrElse(nested, Array.empty<Item>), id, depth + 1)];
            });

        const rankValues = (entries: readonly Entry<Item>[], name: string, messages: ReturnType<typeof texts>): ((entry: Entry<Item>) => Option.Option<number>) => {
            const control = fields[name]?.control;
            const options = control?._tag === 'Choice' ? control.options.map(({ value }) => value) : [];
            const collator = getCollator(messages.locale);
            const present = entries.flatMap((entry) => Option.toArray(Option.map(toPresent(readValue(entry.item, name)), (value) => ({ entry, value }))));
            const byValue = Order.mapInput(record.order([name]), ({ entry }: (typeof present)[number]) => Record.map(fields, (_, field) => readValue(entry.item, field)));
            const byText = Order.make<(typeof present)[number]>((self, that) => (Predicate.isString(self.value) && Predicate.isString(that.value) ? Number.sign(collator.compare(self.value, that.value)) : byValue(self, that)));
            const sorted = Array.sort(present, byText);
            const ranks = new Map(
                Array.mapAccum(sorted, 0, (rank, row, index) => {
                    const next = index > 0 && byText(sorted[index - 1] ?? row, row) !== 0 ? rank + 1 : rank;
                    return [next, [row.entry.id, next] as const];
                })[1],
            );
            return (entry) =>
                options.length > 0
                    ? encodeText(entry.item, name).pipe(
                          Option.filter(Predicate.isString),
                          Option.map((value) => options.indexOf(value)),
                          Option.filter((index) => index !== -1),
                      )
                    : Option.fromUndefinedOr(ranks.get(entry.id));
        };

        const arrange = ({ items, total }: Source<Item>, requestedQuery: CollectionQuery, messages: ReturnType<typeof texts>): Arrangement<Item> => {
            const isServed = total !== undefined;
            const query = requestedQuery.reconcile(schema);
            const format = Format.of(messages.locale);
            const entries = [...new Map(flatten(items).map((entry) => [entry.id, entry] as const)).values()];
            const entriesById = new Map(entries.map((entry) => [entry.id, entry] as const));
            const { where, text } = readRequest(query.request);
            const passes = record.matches(where);
            const isFiltered = where !== undefined || text !== undefined;
            const searchMatches =
                isServed || text === undefined
                    ? undefined
                    : getSearch(messages)(
                          entries.map(({ item }) => item),
                          text,
                      );
            const matchesById = searchMatches && new Map(searchMatches.map(({ item, ranges }, rank) => [readKey(item), { rank, ranges }] as const));
            const matchingEntries = isServed ? entries : entries.filter(({ id, item }) => matchesById?.has(id) !== false && passes(Record.map(fields, (_, name) => readValue(item, name))));
            const listAncestors = (id: string): readonly string[] => Array.unfold(entriesById.get(id), (entry) => (entry === undefined ? Option.none() : Option.some([entry.id, entriesById.get(entry.list)] as const)));
            const visibleIds = new Set(matchingEntries.flatMap(({ id, depth }) => (depth === 0 ? [id] : listAncestors(id))));
            const terms = [...Array.fromNullishOr(query.group).map(({ field }) => query.sort.find((term) => term.field === field) ?? { field, descending: false }), ...query.sort];
            const orders = isServed ? [] : terms.map(({ field, descending }) => Order.mapInput(orderAbsentLast(Order.Number, descending), rankValues(entries, field, messages)));
            const bySearchRank = Order.mapInput(Order.Number, ({ id, index }: Entry<Item>) => (query.sort.length === 0 ? matchesById?.get(id)?.rank : undefined) ?? index);
            const siblings = Map.groupBy(
                Array.sort(
                    entries.filter(({ id }) => visibleIds.has(id)),
                    Order.combineAll([...orders, bySearchRank]),
                ),
                ({ list }) => list,
            );
            const roots = siblings.get('') ?? [];
            const pageEntries = query.page === null || isServed ? roots : roots.slice((query.page.number - 1) * query.page.size, query.page.number * query.page.size);
            const listRows = (level: readonly Entry<Item>[], list: string): readonly VisibleRow<Item>[] =>
                level.flatMap(({ id, item, depth, isBranch }, index) => {
                    const isCollapsed = isBranch && !isFiltered && query.isCollapsed(id);
                    return [{ id, item, list, depth, position: index + 1, count: level.length, expanded: isBranch ? !isCollapsed : null }, ...(isCollapsed ? [] : listRows(siblings.get(id) ?? [], id))];
                });
            const readGroup = ({ item }: Entry<Item>): { readonly value: string; readonly title: string } => {
                const { field = '', by } = query.group ?? {};
                const bucket = Option.flatMap(Option.all([toPresent(readValue(item, field)), Option.fromUndefinedOr(by)]), ([value, interval]) => toBucket(value, interval, format));
                const plain = Option.map(Option.filter(encodeText(item, field), Predicate.isString), (value) => ({ value, title: formatField(item, field, messages) }));
                return Option.getOrElse(
                    Option.orElse(bucket, () => Option.filter(plain, ({ value }) => value !== '')),
                    () => ({ value: '', title: messages.none }),
                );
            };
            const control = query.group === null ? undefined : fields[query.group.field]?.control;
            const groupedEntries = pageEntries.map((entry) => ({ entry, group: readGroup(entry) }));
            const entriesByGroup = Map.groupBy(groupedEntries, ({ group }) => group.value);
            const titles = new Map([...(control?._tag === 'Choice' ? control.options : []), ...groupedEntries.map(({ group }) => group)].map((group) => [group.value, group.title] as const));
            const lists =
                query.group === null
                    ? [{ id: '', title: null, count: pageEntries.length, collapsed: false, rows: listRows(pageEntries, '') }]
                    : [...titles].map(([id, label]) => ({
                          id,
                          title: label,
                          count: entriesByGroup.get(id)?.length ?? 0,
                          collapsed: query.isCollapsed(id),
                          rows: query.isCollapsed(id)
                              ? []
                              : listRows(
                                    (entriesByGroup.get(id) ?? []).map(({ entry }) => entry),
                                    id,
                                ),
                      }));
            return {
                query,
                lists,
                rows: lists.flatMap(({ rows }) => rows),
                entriesById,
                total: isServed ? total : matchingEntries.length,
                listAncestors,
                findPage: (id) =>
                    query.page === null || isServed
                        ? null
                        : Math.floor(
                              Number.max(
                                  0,
                                  roots.findIndex((entry) => entry.id === listAncestors(id).at(-1)),
                              ) / query.page.size,
                          ) + 1,
                findRanges: (id, name) => matchesById?.get(id)?.ranges(name) ?? [],
                isFiltered,
                idsByList: {
                    '': [],
                    ...Record.fromEntries(entries.filter(({ isBranch }) => isBranch).map(({ id }) => [id, []] as const)),
                    ...Record.fromEntries(Array.fromIterable(siblings).map(([list, level]) => [list, level.map(({ id }) => id)] as const)),
                    ...(query.group !== null && Record.fromEntries(lists.map(({ id }) => [id, (entriesByGroup.get(id) ?? []).map(({ entry }) => entry.id)] as const))),
                },
            };
        };
        const getCache = Function.memoize((_items: readonly Item[]) => MutableRef.make<{ readonly inputs: readonly unknown[]; readonly arrangement: Arrangement<Item> } | undefined>(undefined));
        const arrangeCached = (source: Source<Item>, query: CollectionQuery, messages: ReturnType<typeof texts>): Arrangement<Item> => {
            const cache = getCache(source.items);
            const inputs = [source.total, query, messages];
            const previous = MutableRef.get(cache);
            const arrangement = previous?.inputs.every((value, index) => Equal.equals(value, inputs[index])) === true ? previous.arrangement : arrange(source, query, messages);
            MutableRef.set(cache, { inputs, arrangement });
            return arrangement;
        };

        const readBoard = (
            { entriesById, idsByList, query }: Arrangement<Item>,
            {
                accept,
                capacity,
                dragType,
                hasOwnLists,
                refused,
                selected,
            }: { readonly accept?: readonly string[] | undefined; readonly hasOwnLists: boolean; readonly capacity?: number | Record.ReadonlyRecord<string, number> | undefined; readonly dragType?: string | undefined; readonly refused?: typeof Refused.Type; readonly selected: HashSet.HashSet<string> },
        ): typeof DragPlacement.Board.Type => {
            const lists = query.group === null ? idsByList : Record.remove(idsByList, '');
            const limit = (id: string) => (Predicate.isNumber(capacity) ? capacity : capacity?.[id]);
            const shared = { operations: ['move'] as const, ...(accept !== undefined && { accept: [...accept, dragType ?? ''] }), ...(hasOwnLists && { accept: [] }) };
            return {
                lists,
                selected,
                still: HashSet.fromIterable(
                    entriesById
                        .values()
                        .filter(({ item }) => (disabled?.(item) ?? false) !== false)
                        .map(({ id }) => id),
                ),
                zones: children === undefined ? Record.map(lists, (_, id) => ({ ...shared, capacity: limit(id) })) : { '': { ...shared, indent: treeIndent } },
                closed: HashSet.fromIterable(Record.keys(lists).filter((id) => id !== '' && query.isCollapsed(id))),
                ...(dragType !== undefined && { types: Record.fromEntries(Array.fromIterable(entriesById.keys()).map((id) => [id, dragType] as const)) }),
                ...(refused !== undefined && { refused }),
            };
        };

        const moveItems = (items: readonly Item[], { idsByList, entriesById }: Arrangement<Item>, { ids, list, before }: Pick<CollectionMove<Item>, 'ids' | 'list' | 'before'>): readonly Item[] => {
            const movedIds = new Set(ids);
            const movedItems = ids.flatMap((id) => Array.fromNullishOr(entriesById.get(id)).map(({ item }) => item));
            const insert = (level: readonly Item[]): readonly Item[] => {
                const last = level.findLastIndex((item) => idsByList[list]?.includes(readKey(item)));
                const index = before === null ? last + 1 : level.findIndex((item) => readKey(item) === before);
                return level.toSpliced(index === -1 || (before === null && last === -1) ? level.length : index, 0, ...movedItems);
            };
            const rebuild = (level: readonly Item[], parent: string): readonly Item[] => {
                const remaining = level.filter((item) => !movedIds.has(readKey(item))).map((item) => Option.match(readChildren(item), { onNone: () => item, onSome: (nested) => children?.replace(rebuild(nested, readKey(item)), item) ?? item }));
                return parent === (children === undefined ? '' : list) ? insert(remaining) : remaining;
            };
            return rebuild(items, '');
        };

        const readSelection = ({ entriesById, query, total }: Arrangement<Item>, selected: HashSet.HashSet<string>, isAllMatching: boolean): CollectionSelection<Item> => ({
            ids: new Set(selected),
            except: isAllMatching ? query : null,
            count: isAllMatching ? Option.getOrNull(Option.map(Option.fromNullishOr(total), (totalCount) => totalCount - HashSet.size(selected))) : HashSet.size(selected),
            rows: entriesById
                .values()
                .filter(({ id }) => isAllMatching !== HashSet.has(selected, id))
                .map(({ item }) => item)
                .toArray(),
        });

        // --- [COMPONENT]

        const Events = UiSchema.TaggedEnum({
            Queried: { query: CollectionQuery },
            Selected: { selection: Schema.declare((value): value is CollectionSelection<Item> => Predicate.hasProperty(value, 'ids')) },
            Opened: { item: Schema.declare((value): value is Item => value !== undefined) },
            ChangedCurrent: { id: Schema.String },
            Ended: {},
            Moved: { move: Schema.declare((value): value is CollectionMove<Item> => Predicate.hasProperty(value, 'before')) },
        });

        const Rows = Html.component({
            name: 'Collection',
            props: Schema.Struct({
                label: Schema.String,
                items: Schema.declare((value): value is readonly Item[] => Array.isArray(value)).pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'items come from the parent'), encode: SchemaGetter.succeed(null) })),
                total: Schema.UndefinedOr(Schema.NullOr(Schema.Int)),
                roles: Roles,
                hasItemAction: Schema.Boolean,
                hasLinks: Schema.Boolean,
                isMovable: Schema.Boolean,
                hasOwnLists: Schema.Boolean,
                axis: Schema.UndefinedOr(Schema.Literals(['inline', 'block'])),
                capacity: Schema.UndefinedOr(Schema.Union([Schema.Int, Schema.Record(Schema.String, Schema.Int)])),
                dragType: Schema.UndefinedOr(Schema.String),
                accept: Schema.UndefinedOr(Schema.Array(Schema.String)),
                canDrop: Schema.declare((value): value is CanDrop<Item> => Predicate.isFunction(value)).pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'rules come from the parent'), encode: SchemaGetter.succeed(null) }), Schema.UndefinedOr),
                isSelectable: Schema.Boolean,
                query: Schema.UndefinedOr(CollectionQuery),
                selected: Schema.UndefinedOr(Schema.HashSet(Schema.String)),
                current: Schema.UndefinedOr(Schema.String),
            }),
            model: State,
            message: Message,
            events: Events,
            shares: { key: QueryKey, value: ({ model, props }) => props.query ?? model.query, schema: CollectionQuery, receives: ['Queried'] },
            reads: { locale: { provider: LocaleProvider, optional: true } },
        }).make({
            init: ({ props: { query = CollectionQuery.empty, current } }) => ({ query, selection: ListSelection.empty, isAllMatching: false, current: current ?? null, focus: { id: undefined, request: 0 }, drag: undefined, refused: [], followsEnd: true }),
            onPropsChange: (props, previous) => {
                const currentChange = props.current !== undefined && props.current !== previous.current ? Message.ChangedCurrent({ id: props.current }) : undefined;
                return currentChange ?? (props.items === previous.items ? undefined : Message.Reconciled({ previous: flatten(previous.items).map(({ id }) => id) }));
            },
            update: ($, message) => {
                const { props, model } = $;
                const query = props.query ?? model.query;
                const arrangement = arrangeCached(props, query, texts($.reads.locale));
                const isDisabledId = (id: string) => Option.exists(Option.fromUndefinedOr(arrangement.entriesById.get(id)), ({ item }) => (disabled?.(item) ?? false) !== false);
                const selection = props.selected === undefined ? model.selection : ListSelection.make({ ...model.selection, selected: props.selected });
                const ids = arrangement.rows.map(({ id }) => id);
                const select = (event: typeof ListSelection.Event.Type, changes: Partial<typeof State.Type> = {}) => {
                    const next = selection.transition(event, { ids, behavior: 'toggle', isLocked: isDisabledId, exists: (id) => arrangement.entriesById.has(id) || props.total !== undefined });
                    const isAllMatching = changes.isAllMatching ?? model.isAllMatching;
                    const isUnchanged = Equal.equals(next.selected, selection.selected) && isAllMatching === model.isAllMatching;
                    return $.evolve({ ...changes, selection: next }).emit(...(isUnchanged ? [] : [Events.Selected({ selection: readSelection(arrangement, next.selected, isAllMatching) })]));
                };
                const changeQuery = (next: CollectionQuery, changes: Partial<typeof State.Type> = {}) => {
                    const isSame = Equal.equals(next.request, query.request);
                    return $.evolve({ ...changes, query: next, ...(model.isAllMatching && !isSame && { isAllMatching: false, selection: ListSelection.empty }) }).emit(...(Equal.equals(next, query) ? [] : [Events.Queried({ query: next })]));
                };
                const showRow = (id: string, changes: Partial<typeof State.Type> = {}) => {
                    const expandedQuery = arrangement
                        .listAncestors(id)
                        .slice(1)
                        .reduce((expanded, parent) => expanded.toggleCollapsed(parent, false), query);
                    const number = arrangement.findPage(id);
                    return changeQuery(query.page === null || number === null ? expandedQuery : expandedQuery.with({ page: { ...query.page, number } }), { current: id, ...changes });
                };
                const requestFocus = (id: string) => ({ current: id, focus: { id, request: model.focus.request + 1 } });
                const board = readBoard(arrangement, { ...props, refused: model.refused, selected: selection.selected });
                const findDestination = (place: typeof DragPlacement.Place.Type): Option.Option<Pick<CollectionMove<Item>, 'list' | 'before'>> =>
                    DragPlacement.Place.match(place, { Between: ({ list, before }) => Option.some({ list, before }), On: ({ id }) => Option.some({ list: id, before: null }).pipe(Option.filter(({ list }) => !arrangement.entriesById.has(list))), At: () => Option.none() });
                const describeDrag = (step: (typeof Drag.Type)['step'], payload: typeof DragPlacement.Payload.Type, place: Option.Option<typeof DragPlacement.Place.Type>, refusal?: typeof DragPlacement.Refusal.Type): typeof Drag.Type => {
                    const target = Option.filter(place, DragPlacement.Place.guards.Between);
                    const { position, count } = Option.getOrElse(
                        Option.flatMap(target, (between) => DragPlacement.position(board.lists, { payload, place: between, operation: 'move' })),
                        () => ({ position: 0, count: 0 }),
                    );
                    return { step, ids: payload.ids, list: Option.match(Option.flatMap(place, findDestination), { onNone: () => payload.from ?? '', onSome: ({ list }) => list }), position, count, refusal, origin: model.drag?.origin };
                };
                const checkDrop = (payload: typeof DragPlacement.Payload.Type, list: string): Option.Option<boolean | string> => {
                    const items = payload.ids.flatMap((id) => Array.fromNullishOr(arrangement.entriesById.get(id))).map(({ item }) => item);
                    return Array.findFirst(
                        items.map((item) => props.canDrop?.(item, { list }) ?? true),
                        (answer) => answer !== true,
                    );
                };
                const drop = (payload: typeof DragPlacement.Payload.Type, place: typeof DragPlacement.Place.Type) => {
                    const rules = DragPlacement.of(board);
                    const isUnchanged = Option.exists(
                        Option.orElse(Option.fromUndefinedOr(model.drag?.origin), () => Option.flatMap(Array.head(payload.ids), (id) => rules.origin(payload, id))),
                        Equal.equals(place),
                    );
                    const destination = Option.filter(findDestination(place), ({ list }) => !isUnchanged && Option.isNone(checkDrop(payload, list)) && Option.isNone(rules.refusal(payload, place)));
                    return Option.match(destination, {
                        onNone: () => $.evolve({ drag: undefined, refused: [] }),
                        onSome: ({ list, before }) =>
                            $.evolve({ drag: props.hasOwnLists || Record.has(board.lists, list) ? { ...describeDrag('dropped', payload, Option.some(place)), origin: undefined } : undefined, refused: [] }).emit(
                                Events.Moved({ move: { ids: payload.ids, from: payload.from, list, before, items: Record.has(board.lists, list) ? moveItems(props.items, arrangement, { ids: payload.ids, list, before }) : props.items } }),
                            ),
                    });
                };
                const findRefusal = (payload: typeof DragPlacement.Payload.Type, list: string) => Option.map(checkDrop(payload, list), (answer) => DragPlacement.Refusal.cases.Refused.make({ reason: Predicate.isString(answer) ? answer : '' }));
                const refuse = (payload: typeof DragPlacement.Payload.Type): typeof Refused.Type =>
                    DragPlacement.of(board)
                        .places(payload)
                        .flat()
                        .filter(DragPlacement.Place.guards.Between)
                        .flatMap((place) => Option.toArray(Option.map(findRefusal(payload, place.list), (refusal) => ({ place, refusal }))));
                const reportCurrent = (id: string) => (id === model.current ? [] : [Events.ChangedCurrent({ id })]);
                const activate = (id: string) =>
                    Option.match(
                        Option.filter(Option.fromUndefinedOr(arrangement.entriesById.get(id)), () => !isDisabledId(id)),
                        { onNone: () => $.model, onSome: ({ item }) => (props.hasItemAction ? $.evolve({ current: id }).emit(...reportCurrent(id), Events.Opened({ item })) : select(ListSelection.Event.Toggled({ ids: [id] }), { current: id }).emit(...reportCurrent(id))) },
                    );
                return Message.match(message, {
                    Queried: ({ query: next }) => changeQuery(next, { focus: { ...model.focus, id: undefined } }),
                    ClearedFilters: () => {
                        const cleared = query.with({ text: '', conditions: [] });
                        const hasFocusableRows = props.isSelectable || props.hasItemAction || props.roles.root === 'treegrid';
                        const [first] = hasFocusableRows ? arrangeCached(props, cleared, texts($.reads.locale)).rows : [];
                        return first === undefined ? changeQuery(cleared).run(Command.asNoop(HtmlCommand.Focus.make({ ref: SearchRef }))) : changeQuery(cleared, requestFocus(first.id)).emit(...reportCurrent(first.id));
                    },
                    Reconciled: ({ previous }) => select(ListSelection.Event.Reconciled({ previous })),
                    Moved: ({ id, shift, keepSelection }) => (props.isSelectable ? select(ListSelection.ofMove({ id, shift, keepSelection }, { behavior: 'toggle' }), { current: id }) : $.evolve({ current: id })).emit(...reportCurrent(id)),
                    Pressed: ({ id, ...press }) => {
                        const isMarking = press.shift || press.ctrl || press.meta || (press.pointerType === 'touch' && !HashSet.isEmpty(selection.selected));
                        return props.isSelectable && isMarking && !isDisabledId(id) ? select(ListSelection.ofPress(id, press, { behavior: 'toggle' }), { current: id }).emit(...reportCurrent(id)) : activate(id);
                    },
                    Picked: ({ id }) => activate(id),
                    Selected: ({ event }) => select(event),
                    SelectedResults: ({ isAllMatching }) => {
                        const focusId = isAllMatching ? undefined : (ids.find((id) => id === model.current) ?? ids[0]);
                        return select(ListSelection.Event.Replaced({ ids: [] }), { isAllMatching, ...(focusId !== undefined && requestFocus(focusId)) });
                    },
                    ChangedCurrent: ({ id }) => showRow(id),
                    RequestedFocus: ({ id }) => showRow(id, requestFocus(id)).emit(...reportCurrent(id)),
                    Dragged: ({ event }) =>
                        DragDrop.Event.match(event, {
                            Lifted: ({ payload }) => {
                                const origin = props.hasOwnLists ? Option.none() : Option.flatMap(Array.head(payload.ids), (id) => DragPlacement.of(board).origin(payload, id));
                                return $.evolve({ refused: refuse(payload), drag: { ...describeDrag('lifted', payload, origin), origin: Option.getOrUndefined(origin) } });
                            },
                            Targeted: ({ payload, place, refusal }) => {
                                const drawnList = Option.filter(place, DragPlacement.Place.guards.On).pipe(
                                    Option.filter(({ id }) => props.hasOwnLists && !arrangement.entriesById.has(id)),
                                    Option.map(({ id }) => id),
                                );
                                const isDescribed = Option.isSome(drawnList) || Option.exists(place, DragPlacement.Place.guards.Between);
                                const next = Option.match(
                                    Option.orElse(refusal, () => Option.flatMap(drawnList, (list) => findRefusal(payload, list))),
                                    { onNone: () => (isDescribed ? describeDrag('moved', payload, place) : model.drag), onSome: (reason) => describeDrag('refused', payload, place, reason) },
                                );
                                const lifted = Option.filter(Option.fromUndefinedOr(model.drag), ({ step }) => step === 'lifted' && Option.isNone(refusal));
                                const isAtOrigin = Option.exists(lifted, ({ list, position }) => next?.list === list && next.position === position);
                                const isFirstPlace = Option.isSome(drawnList) && Option.exists(lifted, ({ origin }) => origin === undefined);
                                const changed = isFirstPlace ? { ...describeDrag('lifted', payload, place), origin: Option.getOrUndefined(place) } : next;
                                return isAtOrigin ? $.model : $.evolve({ drag: changed });
                            },
                            Rested: ({ place }) => (DragPlacement.Place.guards.Between(place) && query.isCollapsed(place.list) ? changeQuery(query.toggleCollapsed(place.list, false)) : $.model),
                            Dropped: ({ payload, place }) => drop(payload, place),
                            Received: () => $.evolve({ drag: undefined, refused: [] }),
                            Exited: () => $.evolve({ drag: undefined, refused: [] }),
                            Cancelled: () => $.evolve({ drag: model.drag && { ...model.drag, step: 'cancelled', origin: undefined }, refused: [] }),
                        }),
                    MovedSelection: ({ index }) =>
                        Option.match(
                            Option.flatMap(
                                Array.findFirst(ids, (id) => HashSet.has(selection.selected, id)),
                                (id) => DragPlacement.of(board).payload(id),
                            ),
                            {
                                onNone: () => $.model,
                                onSome: (payload) => {
                                    const list = payload.from ?? '';
                                    const siblings = (board.lists[list] ?? []).filter((id) => !payload.ids.includes(id));
                                    return drop(payload, DragPlacement.Place.cases.Between.make({ list, before: siblings[index] ?? null }));
                                },
                            },
                        ),
                    FollowChanged: ({ followsEnd }) => $.evolve({ followsEnd }),
                    ChangedEndVisibility: ({ isVisible }) => $.emit(...(isVisible ? [Events.Ended()] : [])),
                });
            },
            parts: (p, model) => {
                const { props } = p;
                const messages = texts(p.reads.locale);
                const query = props.query ?? model.query;
                const arrangement = arrangeCached(props, query, messages);
                const selected = props.selected ?? model.selection.selected;
                const isSelected = (id: string) => model.isAllMatching !== HashSet.has(selected, id);
                const rows = new Map(arrangement.rows.map((row) => [row.id, row] as const));
                const readDisabled = (item: Item) => disabled?.(item) ?? false;
                const isInteractive = props.isSelectable || props.hasItemAction;
                const isTree = props.roles.root === 'treegrid';
                const isRightToLeft = Locale.directionOf(messages.locale) === 'rtl';
                const getLabel = (id: string) => UndefinedOr.match(arrangement.entriesById.get(id), { onUndefined: () => arrangement.lists.find((list) => list.id === id)?.title ?? '', onDefined: ({ item }) => formatField(item, titleField, messages) });
                const lists = arrangement.lists.map((list) => ({ ...list, rows: list.rows.map(({ item, ...row }): CollectionRow<Item> => ({ item, ...row, selected: isSelected(row.id), disabled: readDisabled(item) })) }));
                const readBranchKey = (id: string) => (event: Html.KeyPayload) => {
                    const row = rows.get(id);
                    const { inward, outward } = isRightToLeft ? { inward: 'ArrowLeft', outward: 'ArrowRight' } : { inward: 'ArrowRight', outward: 'ArrowLeft' };
                    const child = arrangement.rows.find(({ list }) => list === id)?.id;
                    const expand = row?.expanded === false ? Message.Queried({ query: query.toggleCollapsed(id, false) }) : undefined;
                    const enter = row?.expanded === true && child !== undefined ? Message.RequestedFocus({ id: child }) : undefined;
                    const collapse = row?.expanded === true ? Message.Queried({ query: query.toggleCollapsed(id, true) }) : undefined;
                    const leave = row !== undefined && row.depth > 0 ? Message.RequestedFocus({ id: row.list }) : undefined;
                    return Record.get({ [inward]: expand ?? enter, [outward]: collapse ?? leave }, event.key).pipe(Option.getOrUndefined);
                };
                const canReorder = props.isMovable && !props.hasOwnLists && !arrangement.isFiltered && query.sort.length === 0;
                const movable = canReorder
                    ? Array.findFirst(arrangement.rows, ({ id }) => isSelected(id)).pipe(
                          Option.flatMap(({ id }) => DragPlacement.of(readBoard(arrangement, { ...props, selected })).payload(id)),
                          Option.map(({ from, ids }) => {
                              const list = arrangement.idsByList[from ?? ''] ?? [];
                              const remainingIds = list.filter((id) => !ids.includes(id));
                              const first = list.findIndex((id) => ids.includes(id));
                              return { index: remainingIds.filter((id) => list.indexOf(id) < first).length, count: remainingIds.length + 1 };
                          }),
                          Option.getOrUndefined,
                      )
                    : undefined;
                return {
                    label: props.label,
                    messages,
                    query,
                    title: titleField,
                    lists,
                    rows: lists.flatMap((list) => list.rows),
                    current: rows.has(model.current ?? '') ? model.current : (arrangement.rows[0]?.id ?? null),
                    isInteractive,
                    isSelectable: props.isSelectable,
                    isFiltered: arrangement.isFiltered,
                    total: arrangement.total,
                    selection: readSelection(arrangement, selected, model.isAllMatching),
                    hidden: arrangement.entriesById
                        .values()
                        .filter(({ id }) => isSelected(id) && !rows.has(id))
                        .toArray().length,
                    formatField: (id: string, name: string) => UndefinedOr.match(arrangement.entriesById.get(id), { onUndefined: () => [], onDefined: ({ item }) => SearchMatcher.segments(formatField(item, name, messages), arrangement.findRanges(id, name)) }),
                    getItem: (id: string) => arrangement.entriesById.get(id)?.item,
                    getLabel,
                    ids: arrangement.rows.filter(({ item }) => readDisabled(item) === false).map(({ id }) => id),
                    movable,
                    drag: model.drag,
                    container: p.part('div', (b) => {
                        const element = b.attr('data-interactive', isInteractive ? '' : undefined).style({ '--indent': `${treeIndent}px` });
                        return props.isMovable ? element.onMount(DragDrop({ ...readBoard(arrangement, { ...props, refused: model.refused, selected }), disabled: !canReorder && !props.hasOwnLists }).pipe(Mount.map((event) => Message.Dragged({ event })))) : element;
                    }),
                    dragHandle: p.part('button', (b, id: string) => b.attrs({ type: 'button', 'aria-label': messages.move({ label: getLabel(id) }), [DragDrop.handle]: '', [RovingFocus.widget]: 'inner' })),
                    moveTrigger: p.part('button', (b, index: number) => b.on('click', Message.MovedSelection({ index }))),
                    movePosition: p.part('select', (b, index: number) => b.value(`${index}`).on('change', ({ value }) => Message.MovedSelection({ index: globalThis.Number(value) }))),
                    root: p.part(containerTags, (b) =>
                        b
                            .attrs({
                                [DragDrop.zone]: props.isMovable && !props.hasOwnLists && query.group === null ? '' : undefined,
                                role: props.roles.root === 'list' && query.group !== null ? 'group' : props.roles.root,
                                'aria-label': props.label,
                                'aria-multiselectable': props.isSelectable && choosableRoles.has(props.roles.row) ? 'true' : undefined,
                            })
                            .onMount(
                                RovingFocus({ current: model.current ?? undefined, typeahead: true, order: UndefinedOr.map(props.axis, (axis) => ({ groups: [arrangement.rows.map(({ id }) => id)], axis })), focus: model.focus.id === undefined ? undefined : { ...model.focus, id: model.focus.id } }).pipe(
                                    Mount.map((event) => RovingFocus.Event.match(event, { Moved: Message.Moved, Picked: Message.Picked, Toggled: ({ id, shift }) => Message.Selected({ event: ListSelection.ofPress(id, { shift }, { behavior: 'toggle' }) }), RequestedScroll: ({ id }) => Message.RequestedFocus({ id }) })),
                                ),
                            ),
                    ),
                    list: p.part(containerTags, (b, id: string) => b.attrs({ role: props.roles.list, [DragDrop.zone]: props.isMovable ? id : undefined, 'data-drop': model.drag?.step === 'moved' && model.drag.list === id ? '' : undefined, 'aria-label': getLabel(id) === '' ? undefined : getLabel(id) })),
                    chunks: chunkRows<Item>,
                    chunk: p.part(containerTags, (b, { rows: chunkedRows }: CollectionChunk<Item>) => b.attrs({ role: 'presentation', 'aria-label': undefined }).style({ '--row-count': `${chunkedRows.length}`, '--first-row': `${chunkedRows[0].position}` })),
                    row: p.part(rowTags, (b, id: string) => {
                        const row = rows.get(id);
                        const isDisabled = UndefinedOr.map(row, ({ item }) => readDisabled(item)) ?? false;
                        const element = b.attrs({
                            role: props.roles.row,
                            'aria-label': isInteractive || isTree ? getLabel(id) : undefined,
                            [RovingFocus.item]: isInteractive || isTree ? id : undefined,
                            [DragDrop.item]: props.isMovable ? id : undefined,
                            'aria-selected': props.isSelectable && choosableRoles.has(props.roles.row) ? `${isSelected(id)}` : undefined,
                            'aria-current': props.current === id ? 'true' : undefined,
                            'aria-disabled': isDisabled === false ? undefined : 'true',
                            'aria-description': Predicate.isString(isDisabled) ? isDisabled : undefined,
                            ...(isTree && row !== undefined && { 'aria-level': `${row.depth + 1}`, 'aria-posinset': `${row.position}`, 'aria-setsize': `${row.count}`, 'aria-expanded': row.expanded === null ? undefined : `${row.expanded}` }),
                            'data-selected': isSelected(id) ? '' : undefined,
                            'data-current': model.current === id ? '' : undefined,
                        });
                        const focusable = isTree ? element.on('keydown', readBranchKey(id), { preventDefault: true }) : element;
                        return isInteractive && !props.hasLinks ? focusable.on('click', ({ shift, ctrl, meta, pointerType }) => Message.Pressed({ id, shift, ctrl, meta, pointerType })) : focusable;
                    }),
                    cell: p.part((b) => b.attr('role', props.roles.cell)),
                    expandButton: p.part('button', (b, id: string) => {
                        const isCollapsed = !(rows.get(id)?.expanded ?? !query.isCollapsed(id));
                        return b.attrs({ type: 'button', 'aria-expanded': `${!isCollapsed}`, 'aria-label': messages[isCollapsed ? 'expand' : 'collapse']({ label: getLabel(id) }), [RovingFocus.widget]: 'inner' }).on('click', Message.Queried({ query: query.toggleCollapsed(id) }));
                    }),
                    checkbox: p.part('button', (b, ids: readonly string[], label: string) => {
                        const count = ids.filter(isSelected).length;
                        const checked = count > 0 && count === ids.length;
                        return b.attrs({ role: 'checkbox', type: 'button', 'aria-label': label, 'aria-checked': count > 0 && !checked ? 'mixed' : `${checked}`, 'data-checked': checked ? '' : undefined, [RovingFocus.widget]: 'inner' }).on('click', Message.Selected({ event: ListSelection.Event.Toggled({ ids }) }));
                    }),
                    allMatchingButton: p.part('button', (b, isAllMatching: boolean) => b.on('click', Message.SelectedResults({ isAllMatching }))),
                    rowTrigger: p.part(triggerTags, (b, id: string) => b.on('click', Message.RequestedFocus({ id }))),
                    queryTrigger: p.part(triggerTags, (b, next: CollectionQuery) => b.on('click', Message.Queried({ query: next }))),
                    queryMount: p.part(triggerTags, (b, changes: Mount.Issued<CollectionQuery, never, HTMLElement, never>) => b.onMount(Mount.map(changes, (next) => Message.Queried({ query: next })))),
                    clearFiltersButton: p.part('button', (b) => b.on('click', Message.ClearedFilters())),
                    search: p.part('input', (b) =>
                        b
                            .ref(SearchRef)
                            .value(query.text)
                            .on('input', ({ value }) => Message.Queried({ query: query.with({ text: value }) }))
                            .on(
                                'keydown',
                                ({ key: pressedKey, composing }) => {
                                    const [first] = arrangement.rows;
                                    const messagesByKey: Record.ReadonlyRecord<string, typeof Message.Type | undefined> = {
                                        ArrowDown: UndefinedOr.map(first, ({ id }) => Message.RequestedFocus({ id })),
                                        Enter: query.text === '' ? undefined : UndefinedOr.map(first, ({ id }) => Message.Picked({ id })),
                                        Escape: query.text === '' ? undefined : Message.Queried({ query: query.with({ text: '' }) }),
                                    };
                                    return composing ? undefined : Record.get(messagesByKey, pressedKey).pipe(Option.getOrUndefined);
                                },
                                { preventDefault: true },
                            ),
                    ),
                    followsEnd: model.followsEnd,
                    scroller: p.part('div', (b) => (isInteractive || isTree ? b : b.attrs({ tabindex: '0', role: 'group', 'aria-label': props.label })).onMount(FollowEnd({ followsEnd: model.followsEnd }).pipe(Mount.map((followsEnd) => Message.FollowChanged({ followsEnd }))))),
                    endButton: p.part('button', (b) => b.on('click', Message.FollowChanged({ followsEnd: true }))),
                    endSentinel: p.part('div', (b) => b.onMount(HtmlMount.OnScreen({ rootMargin: '100%' }).pipe(Mount.map((isVisible) => Message.ChangedEndVisibility({ isVisible }))))),
                };
            },
        });
        const DecoratedRows = decorate(Rows);

        return <Msg, R = never, E = never>(h: Localized<Msg>, options: CollectionOptions<Item, keyof F & string, Msg, R, E>) => {
            const { key: instance, label, items, item: draw, lanes, groups = 'stacked', capacity, layout, anchor, search, filters, more, onEnd, actions, dragType, accept, canDrop, onMove, query, onQuery, selected, onSelect, itemAction, current, onCurrent, empty, ...look } = options;
            const source = Predicate.hasProperty(items, 'rows') ? items : { rows: items, total: undefined };
            const isSelectable = onMove !== undefined || actions !== undefined || onSelect !== undefined || selected !== undefined;
            const readHref = (item: Item) => Option.flatMap(Option.fromUndefinedOr(itemAction?.(item)), (action) => ('href' in action ? Option.some(action.href) : Option.none()));
            return DecoratedRows(h, {
                ...(instance !== undefined && { key: instance }),
                props: {
                    label,
                    items: source.rows,
                    total: source.total,
                    roles: layout?.roles ?? deriveRoles(isSelectable || itemAction !== undefined, children !== undefined),
                    hasItemAction: itemAction !== undefined,
                    hasLinks: source.rows.some((item) => Option.isSome(readHref(item))),
                    isSelectable,
                    isMovable: onMove !== undefined,
                    hasOwnLists: layout?.labelList !== undefined,
                    axis: layout?.axis,
                    capacity,
                    dragType,
                    accept,
                    canDrop,
                    query,
                    selected: selected && HashSet.fromIterable(selected),
                    current,
                },
                onEmit: {
                    Queried: ({ query: next }) => onQuery?.(next),
                    Selected: ({ selection }) => onSelect?.(selection),
                    Opened: ({ item }) => {
                        const action = itemAction?.(item);
                        return action !== undefined && 'message' in action ? action.message : undefined;
                    },
                    ChangedCurrent: ({ id }) => onCurrent?.(id),
                    Ended: () => onEnd,
                    Moved: ({ move }) => onMove?.(move),
                },
                view: (parts) => {
                    const { messages, selection, lists } = parts;
                    const format = Format.of(messages.locale);
                    const sharedMessages = LocaleProvider.text(messages.locale);
                    const text = (id: string, name: string) => parts.formatField(id, name).map(({ text: piece, matched }, index) => (matched ? h.mark.key(`${index}`).children(piece) : piece));
                    const item = (id: string): View.Input<Msg, R> => UndefinedOr.match(parts.getItem(id), { onUndefined: () => undefined, onDefined: (value) => draw?.(value, (name) => text(id, name)) ?? text(id, titleField) });
                    const rowsById = new Map(parts.rows.map((row) => [row.id, row] as const));
                    const controls = (id: string): View.Input<Msg> => {
                        const row = rowsById.get(id);
                        const href = Option.flatMap(Option.fromUndefinedOr(row), (visibleRow) => readHref(visibleRow.item));
                        return [
                            Predicate.isBoolean(row?.expanded) ? parts.expandButton(h.button.key('collapse'), id) : undefined,
                            onMove === undefined ? undefined : parts.dragHandle(h.button.key('handle'), id),
                            isSelectable ? parts.checkbox(h.button.key('checkbox'), [id], messages.select({ label: parts.getLabel(id) })) : undefined,
                            Option.match(href, { onNone: () => undefined, onSome: (value) => h.a.key('link').attrs({ href: value, class: 'part-Collection-link', 'aria-label': parts.getLabel(id), [RovingFocus.widget]: '' }) }),
                        ];
                    };
                    const collection: CollectionParts<Item, Msg, R> = { ...parts, fields, controls, item, text };
                    const button = (name: string) => decorate(h.button, 'button', { size: 's', variant: 'ghost' }).attrs({ type: 'button', 'data-collection': name });
                    const renderRow = (row: CollectionRow<Item>) => parts.row(h.div.key(row.id).style({ '--depth': `${row.depth}` }), row.id).children(parts.cell(h.div).children(controls(row.id), h.div.key('item').class('part-Collection-item').children(item(row.id))));
                    const renderChunks = (rows: readonly CollectionRow<Item>[]) => parts.chunks(rows).map((chunk) => parts.chunk(h.div.key(chunk.id), chunk).children(chunk.rows.map(renderRow)));
                    const renderList = (list: CollectionList<Item>) => {
                        const limit = Predicate.isNumber(capacity) ? capacity : capacity?.[list.id];
                        const count = limit === undefined ? format.number(list.count) : messages.full({ count: list.count, capacity: limit });
                        const heading = h.div
                            .key(`heading:${list.id}`)
                            .attrs({ class: 'part-Collection-heading', role: parts.isInteractive ? 'row' : undefined, 'data-full': limit !== undefined && list.count >= limit ? '' : undefined })
                            .children(h.div.attr('role', parts.isInteractive ? 'gridcell' : undefined).children(groups === 'stacked' ? parts.expandButton(h.button, list.id) : undefined, h.span.class('part-Collection-title').children(list.title ?? ''), h.span.class('part-Collection-count').children(count)));
                        const body =
                            list.count === 0
                                ? [
                                      h.div
                                          .key('empty')
                                          .attrs({ class: 'part-Collection-emptyList', role: parts.isInteractive ? 'row' : 'listitem' })
                                          .children(h.div.attr('role', parts.isInteractive ? 'gridcell' : undefined).children(empty?.label ?? messages.empty)),
                                  ]
                                : renderChunks(list.rows);
                        return parts.isInteractive ? parts.list(h.div.key(list.id).class('part-Collection-group'), list.id).children(heading, body) : h.div.key(list.id).class('part-Collection-group').children(heading, parts.list(h.div, list.id).children(body));
                    };
                    const isGrouped = parts.query.group !== null;
                    const renderRows = lanes === undefined ? renderChunks : Array.map(renderRow);
                    const visibleLists = lists.filter(({ count }) => groups === 'beside' || count > 0);
                    const isEmpty = parts.rows.length === 0 && visibleLists.every(({ count }) => count === 0);
                    const emptyContent: readonly View.Input<Msg, R>[] = parts.isFiltered
                        ? [h.p(sharedMessages.noResults), parts.clearFiltersButton(button('clear-filters')).children(messages.clearFilters)]
                        : [h.p(empty?.label ?? messages.empty), empty?.description === undefined ? undefined : h.p(empty.description), empty?.trailing];
                    const dragMessage = UndefinedOr.match(parts.drag, {
                        onUndefined: () => '',
                        onDefined: ({ step, ids, list, position, count: total, refusal }) => {
                            const reason = refusal !== undefined && DragPlacement.Refusal.guards.Refused(refusal) ? refusal.reason : '';
                            const listLabel = layout?.labelList === undefined || list === '' ? parts.getLabel(list) : layout.labelList(list, messages.locale);
                            const place = total === 0 ? listLabel : messages.position({ list: listLabel, position, count: total });
                            return reason === '' ? messages[step]({ labels: ids.every((id) => parts.getItem(id) !== undefined) ? ids.map(parts.getLabel) : [messages.rows(ids.length)], list: listLabel, place }) : reason;
                        },
                    });
                    const drawEntries = (): View.Input<Msg, R> =>
                        layout?.draw(h, collection) ??
                        parts
                            .root(
                                h.div
                                    .key('rows')
                                    .attrs({ 'data-groups': isGrouped ? groups : undefined, 'data-lanes': lanes === undefined ? undefined : `${lanes}` })
                                    .style(lanes === undefined ? {} : { '--lanes': `${lanes}` }),
                            )
                            .children(isGrouped ? visibleLists.map(renderList) : renderRows(parts.rows));
                    const drawRows = (): View.Input<Msg, R> =>
                        anchor === 'end' ? [parts.scroller(h.div.key('scroller')).children(h.div.children(drawEntries())), parts.followsEnd ? undefined : parts.endButton(button('scroll-to-end').class('part-Collection-scrollToEnd')).children(sharedMessages.scrollToEnd)] : drawEntries();
                    const count = selection.count ?? 0;
                    const hasSelection = isSelectable && (selection.except !== null || selection.ids.size > 0);
                    const resultCount = parts.total ?? 0;
                    return parts.container(decorate(h.div, 'stack', look)).children(
                        search === undefined && filters === undefined
                            ? undefined
                            : h.div
                                  .key('bar')
                                  .class('part-Collection-bar')
                                  .children(
                                      search === undefined
                                          ? undefined
                                          : decorate(h.div, 'inputGroup')
                                                .key('search')
                                                .children(parts.search(h.input.attrs({ type: 'search', 'aria-label': search, placeholder: search }))),
                                      filters?.(h, { schema, fields, query: parts.query }),
                                  ),
                        isSelectable && !isEmpty
                            ? h.div
                                  .key('selection')
                                  .attrs({ class: 'part-Collection-selection', role: 'group', 'aria-label': messages.selected(count) })
                                  .children(
                                      parts.checkbox(h.button, parts.ids, messages.selectAll).children(messages.selectAll),
                                      h.span.attrs({ role: 'status' }).children(hasSelection ? [messages.selected(count), parts.hidden > 0 ? messages.hidden(parts.hidden) : undefined].filter(Predicate.isNotUndefined).join(', ') : ''),
                                      hasSelection && source.total !== undefined && resultCount > parts.ids.length && selection.except === null ? parts.allMatchingButton(button('select-all-matching'), true).children(messages.selectResults(resultCount)) : undefined,
                                      parts.movable === undefined
                                          ? undefined
                                          : h.div
                                                .key('moves')
                                                .class('part-Collection-actions')
                                                .children(
                                                    parts.moveTrigger(button('move-earlier').attr('aria-disabled', parts.movable.index === 0 ? 'true' : undefined), Math.max(parts.movable.index - 1, 0)).children(messages.moveEarlier),
                                                    parts.moveTrigger(button('move-later').attr('aria-disabled', parts.movable.index === parts.movable.count - 1 ? 'true' : undefined), Math.min(parts.movable.index + 1, parts.movable.count - 1)).children(messages.moveLater),
                                                    parts.movePosition(h.select.key('position').attrs({ class: 'part-Collection-movePosition', 'aria-label': messages.moveTo }), parts.movable.index).children(
                                                        Array.makeBy(parts.movable.count, (index) =>
                                                            h.option
                                                                .key(`${index}`)
                                                                .attr('value', `${index}`)
                                                                .children(sharedMessages.position({ position: index + 1, count: parts.movable?.count ?? 0 })),
                                                        ),
                                                    ),
                                                ),
                                      hasSelection ? h.div.class('part-Collection-actions').children(actions?.(h, selection)) : undefined,
                                      hasSelection ? parts.allMatchingButton(button('clear-selection'), false).children(messages.clear) : undefined,
                                  )
                            : undefined,
                        isEmpty && groups === 'stacked' && layout?.isEmptyVisible !== true
                            ? h.div
                                  .key('empty')
                                  .class('part-Collection-empty')
                                  .children(...emptyContent)
                            : drawRows(),
                        more?._tag === 'Available' ? parts.endSentinel(h.div.key(`end:${parts.rows.length}`)) : undefined,
                        more?._tag === 'Loading' ? h.div.key('loading').attrs({ class: 'part-Collection-more', role: 'status', 'aria-busy': 'true' }).children(messages.loading) : undefined,
                        more?._tag === 'Failed'
                            ? h.div
                                  .key('failed')
                                  .attrs({ class: 'part-Collection-more', role: 'alert' })
                                  .children(messages.failed, onEnd === undefined ? undefined : button('retry').on('click', onEnd).children(messages.retry))
                            : undefined,
                        h.div.key('drag').attrs({ role: 'status', 'aria-live': 'assertive', 'data-visually-hidden': '' }).children(dragMessage),
                        h.div
                            .key('status')
                            .attrs({ role: 'status', 'data-visually-hidden': '' })
                            .children(parts.isFiltered ? sharedMessages.results(parts.total ?? parts.rows.length) : ''),
                    );
                },
            });
        };
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Collection, type CollectionChunk, type CollectionLayout, type CollectionList, type CollectionParts, type CollectionRow };
