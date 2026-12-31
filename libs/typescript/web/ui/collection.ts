import { Format } from '@rasm/intl/format';
import { Locale } from '@rasm/intl/locale';
import { translate } from '@rasm/intl/translate';
import { RecordFields } from '@rasm/records/fields';
import { SearchMatcher } from '@rasm/search/matcher';
import { DragDrop } from '@rasm/web-interaction/drag/drop';
import { DragPlacement } from '@rasm/web-interaction/drag/placement';
import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { FollowEnd } from '@rasm/web-interaction/scroll/follow-end';
import { ListSelection } from '@rasm/web-interaction/selection/list';
import { Array, DateTime, Equal, Function, Hash, HashSet, MutableRef, Number, type Optic, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, Struct, UndefinedOr } from 'effect';
import { Command, Mount, type Query, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand, HtmlMount } from 'effect/ui/html';
import { CollectionQuery } from '#/collections/query';
import { QueryKey } from '#/collections/query-key';
import { Localized } from '#/localized';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const containerTags = ['div', 'ol', 'section', 'table', 'tbody', 'ul'] as const;

const rowTags = ['article', 'div', 'li', 'tr'] as const;

const triggerTags = ['a', 'button', 'div', 'th'] as const;

const selectionRoles: ReadonlySet<string> = new Set(['grid', 'listbox', 'option', 'row']);

const SearchRef = Html.ref('CollectionSearch', 'input');

// --- [TYPES] ---------------------------------------------------------------------------

type QueryChange = CollectionQuery | ((current: CollectionQuery) => CollectionQuery);

interface Row<Item> {
    readonly id: string;
    readonly item: Item;
    readonly list: string;
    readonly depth: number;
    readonly position: number;
    readonly count: number;
    readonly expanded: boolean | null;
}

interface Collection<Item, Msg, R = never> {
    readonly label: string;
    readonly query: CollectionQuery;
    readonly fields: RecordFields;
    readonly title: string;
    readonly lists: readonly { readonly id: string; readonly title: string | null; readonly count: number; readonly chunks: readonly { readonly id: string; readonly rows: Array.NonEmptyReadonlyArray<Row<Item>> }[] }[];
    readonly rows: readonly Row<Item>[];
    readonly current: string | null;
    readonly root: View.Part<(typeof containerTags)[number], [axis?: 'inline' | 'block']>;
    readonly list: View.Part<(typeof containerTags)[number], [id: string]>;
    readonly chunk: View.Part<(typeof containerTags)[number], [rows: Array.NonEmptyReadonlyArray<Row<Item>>]>;
    readonly row: View.Part<(typeof rowTags)[number], [id: string]>;
    readonly expandButton: View.Part<'button', [id: string]>;
    readonly rowTrigger: View.Part<(typeof triggerTags)[number], [id: string]>;
    readonly queryTrigger: View.Part<(typeof triggerTags)[number], [query: QueryChange]>;
    readonly queryMount: View.Part<(typeof triggerTags)[number], [changes: Mount.Issued<CollectionQuery, never, HTMLElement, never>]>;
    readonly controls: (id: string) => View.Input<Msg>;
    readonly item: (id: string) => View.Input<Msg, R>;
    readonly text: (id: string, field: string) => View.Input<Msg>;
}

interface FieldTexts<A> extends NonNullable<NonNullable<Parameters<typeof RecordFields>[1]>[string]> {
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

interface CollectionOptions<Item, Name extends string, Msg, R, E> extends Part {
    readonly key?: string;
    readonly label: string;
    readonly items: readonly Item[] | { readonly rows: readonly Item[]; readonly total: number | null };
    readonly item?: (item: Item, text: (field: Name) => View.Input<Msg>) => View.Input<Msg, R>;
    readonly lanes?: number;
    readonly groups?: 'stacked' | 'beside';
    readonly capacity?: number | Record.ReadonlyRecord<string, number>;
    readonly layout?: { readonly labelList?: (id: string, locale: Intl.Locale) => string; readonly draw: (h: Localized<Msg>, collection: Collection<Item, Msg, NoInfer<R>>) => View.Input<Msg, NoInfer<R>> };
    readonly anchor?: 'end';
    readonly search?: string;
    readonly filters?: (h: Localized<Msg>, options: { readonly schema: Parameters<typeof RecordFields>[0]; readonly fields: RecordFields; readonly query: CollectionQuery }) => View.Input<Msg, R>;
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

interface Entry<Item> extends Pick<Row<Item>, 'id' | 'item' | 'list' | 'depth'> {
    readonly index: number;
    readonly disabled: boolean | string;
    readonly isBranch: boolean;
    readonly values: Record.ReadonlyRecord<string, unknown>;
}

interface Source<Item> {
    readonly items: readonly Item[];
    readonly total: number | null | undefined;
}

const Drag = Schema.Struct({ step: Schema.Literals(['lifted', 'moved', 'refused', 'dropped', 'cancelled']), ids: Schema.Array(Schema.String), list: Schema.String, position: Schema.Int, count: Schema.Int, refusal: Schema.UndefinedOr(DragPlacement.Refusal), origin: Schema.UndefinedOr(DragPlacement.Place) });

const State = Schema.Struct({
    query: CollectionQuery,
    selection: ListSelection,
    isAllMatching: Schema.Boolean,
    current: Schema.NullOr(Schema.String),
    focus: Schema.Struct({ id: Schema.UndefinedOr(Schema.String), request: Schema.Int }),
    drag: Schema.UndefinedOr(Drag),
    refused: DragPlacement.Board.fields.refused,
    followsEnd: Schema.Boolean,
});

const Message = UiSchema.TaggedEnum({
    ...QueryKey.fields,
    ClearedFilters: {},
    Reconciled: { previous: Schema.Array(Schema.String), current: Schema.UndefinedOr(Schema.String) },
    Moved: Struct.omit(RovingFocus.Event.cases.Moved.fields, ['_tag']),
    Pressed: { id: Schema.String, shift: Schema.Boolean, ctrl: Schema.Boolean, meta: Schema.Boolean, pointerType: Schema.String },
    ...Struct.Record(['Picked', 'RequestedFocus', 'ChangedCurrent'], { id: Schema.String }),
    Selected: { event: ListSelection.Event },
    SelectedResults: { isAllMatching: Schema.Boolean },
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

type Interval = NonNullable<NonNullable<CollectionQuery['group']>['by']>;

const calendarUnits: Record.ReadonlyRecord<Exclude<Interval, number>, { readonly start: (dateTime: DateTime.DateTime) => DateTime.DateTime; readonly title: (start: DateTime.DateTime, format: Format) => string }> = {
    day: { start: DateTime.startOf('day'), title: (start, format) => format.date(start, { dateStyle: 'full' }) },
    week: { start: DateTime.startOf('week'), title: (start, format) => format.dateRange(start, DateTime.add(start, { days: 6 }), { dateStyle: 'medium' }) },
    month: { start: DateTime.startOf('month'), title: (start, format) => format.date(start, { month: 'long', year: 'numeric' }) },
    quarter: { start: (dateTime) => DateTime.subtract(DateTime.startOf(dateTime, 'month'), { months: (DateTime.getPart(dateTime, 'month') - 1) % 3 }), title: (start, format) => format.dateRange(start, DateTime.add(start, { months: 2 }), { month: 'short', year: 'numeric' }) },
    year: { start: DateTime.startOf('year'), title: (start, format) => format.date(start, { year: 'numeric' }) },
};

const toBucket = (value: unknown, by: Interval, format: Format) =>
    Predicate.isNumber(by)
        ? Option.map(Option.liftPredicate(value, Predicate.isNumber), (amount) => {
              const low = Math.floor(amount / by) * by;
              return { value: `${low}`, title: format.numberRange(low, low + by) };
          })
        : Option.map(toDateTime(value), (date) => {
              const { start, title } = calendarUnits[by];
              const first = start(date);
              return { value: DateTime.formatIso(first), title: title(first, format) };
          });

const getCollator = Function.memoize((locale: Intl.Locale) => new Intl.Collator(locale, { numeric: true, sensitivity: 'base' }));

const searchable = ({ control }: RecordFields[string]) => 'options' in control || control._tag === 'Instant' || control._tag === 'Number' || (control._tag === 'Text' && !control.secret);

const orderAbsentLast = <A>(order: Order.Order<A>, descending: boolean): Order.Order<Option.Option<A>> => Order.flip(Option.makeOrder(descending ? order : Order.flip(order)));

const Collection = {
    of: <const F extends Parameters<typeof RecordFields>[0]['fields'], Item = Schema.Struct.Type<F>>(
        schema: { readonly fields: F },
        {
            key,
            title,
            toRecord,
            fields: fieldOptions = {},
            children,
            treeIndent = 24,
            averageRowsPerChunk = 17,
            disabled,
        }: {
            readonly key: (keyof F & string) | ((item: Item) => string);
            readonly title?: keyof F & string;
            readonly toRecord?: (item: Item) => Schema.Struct.Type<F>;
            readonly fields?: { readonly [K in keyof F]?: FieldTexts<Schema.Struct.Type<F>[K & keyof Schema.Struct.Type<F>]> };
            readonly children?: Optic.Optional<Item, readonly Item[]>;
            readonly treeIndent?: number;
            readonly averageRowsPerChunk?: number;
            readonly disabled?: (item: Item) => boolean | string;
        },
    ) => {
        const startsChunk = ({ id }: { readonly id: string }): boolean => Hash.string(id) % averageRowsPerChunk === 0;
        const chunkRows = (rows: readonly Row<Item>[]) => Array.match(rows, { onEmpty: () => [], onNonEmpty: (present) => Array.groupWith(present, (row) => !startsChunk(row)).map((chunk) => ({ id: startsChunk(chunk[0]) ? `row:${chunk[0].id}` : `list:${chunk[0].list}`, rows: chunk })) });
        const isTree = children !== undefined;
        const record = CollectionQuery.records(schema);
        const formats: Record.ReadonlyRecord<string, FieldTexts<unknown> | undefined> = fieldOptions;
        const fields: RecordFields = RecordFields<Parameters<typeof RecordFields>[0]['fields']>(schema, fieldOptions);
        const encoders = Record.map(fields, ({ text }) => Schema.encodeUnknownOption(text));
        const optionsByField = Record.map(fields, ({ control }) => ('options' in control ? new Map(control.options.map((option, rank) => [option.value, { title: option.title, rank }] as const)) : undefined));
        const readValues = (item: Item): Entry<Item>['values'] => {
            const values: unknown = toRecord?.(item) ?? item;
            return Predicate.isReadonlyObject(values) ? values : {};
        };
        const encodeText = (values: Entry<Item>['values'], name: string) => Option.flatMap(toPresent(values[name]), (value) => encoders[name]?.(value) ?? Option.none());
        const readKey = (item: Item, values = readValues(item)): string => (Predicate.isFunction(key) ? key(item) : Option.getOrElse(Option.filter(encodeText(values, key), Predicate.isString), () => ''));
        const formatField = ({ values }: Entry<Item>, name: string, messages: ReturnType<typeof texts>): string => {
            const format = Format.of(messages.locale);
            const options = optionsByField[name];
            const hasTitles = (options?.size ?? 0) > 0;
            const plain = (value: unknown) => {
                const text = Array.ensure(encoders[name]?.(value).pipe(Option.getOrUndefined) ?? '').filter(Predicate.isString);
                return hasTitles || text.length > 1 ? format.list(text.map((each) => options?.get(each)?.title ?? each)) : (text[0] ?? '');
            };
            const present = (value: unknown) => (Predicate.isNumber(value) && !hasTitles ? format.number(value) : Option.match(toDateTime(value), { onNone: () => (Predicate.isBoolean(value) ? messages[value ? 'yes' : 'no'] : plain(value)), onSome: (date) => format.date(date, { dateStyle: 'medium' }) }));
            return Option.match(toPresent(values[name]), { onNone: () => '', onSome: (value) => formats[name]?.format?.(Predicate.isNotNullish(value) ? value : '', format) ?? present(value) });
        };
        const names = Record.keys(fields);
        const titleField = title ?? names.find((name) => fields[name]?.control._tag === 'Text' && name !== key) ?? names[0] ?? '';
        const getSearch = Function.memoize((messages: ReturnType<typeof texts>) =>
            new SearchMatcher({ locales: messages.locale }).rank<Entry<Item>, string>({ fields: Record.map(Record.filter(fields, searchable), (_, name) => ({ value: (entry: Entry<Item>) => formatField(entry, name, messages), weight: name === titleField ? 2 : 1 })) }),
        );

        // --- [ARRANGING]

        const readChildren = (item: Item): Option.Option<readonly Item[]> => (children === undefined ? Option.none() : Result.getSuccess(children.getResult(item)));

        const flatten = (items: readonly Item[], list = '', depth = 0): readonly Entry<Item>[] =>
            items.flatMap((item, index) => {
                const values = readValues(item);
                const id = readKey(item, values);
                const nested = readChildren(item);
                return [{ id, item, values, list, depth, index, disabled: disabled?.(item) ?? false, isBranch: Option.isSome(nested) }, ...Option.match(nested, { onNone: () => [], onSome: (rows) => flatten(rows, id, depth + 1) })];
            });

        const indexItems = Function.memoize((items: readonly Item[]) => {
            const entriesById = new Map(flatten(items).map((entry) => [entry.id, entry] as const));
            const entries = entriesById.values().toArray();
            const still = HashSet.fromIterable(entries.filter((entry) => entry.disabled !== false).map(({ id }) => id));
            const listAncestors = (id: string): readonly string[] => Array.unfold(entriesById.get(id), (entry) => (entry === undefined ? Option.none() : Option.some([entry.id, entry.depth === 0 ? undefined : entriesById.get(entry.list)] as const)));
            return { entriesById, entries, still, listAncestors };
        });

        const orderBy = (term: NonNullable<ReturnType<typeof record.decode>['order']>[number], locale: Intl.Locale) => {
            const descending = !Predicate.isString(term);
            const name = descending ? term.descending : term;
            const options = fields[name]?.control._tag === 'Choice' ? optionsByField[name] : undefined;
            const order = <A>(compare: Order.Order<A>, project: (entry: Entry<Item>) => Option.Option<A>) => Order.mapInput(orderAbsentLast(compare, descending), Function.memoize(project));
            const byValue = record.order([name]);
            const collator = getCollator(locale);
            return options === undefined || options.size === 0
                ? order(
                      Order.make<{ readonly value: unknown; readonly values: Entry<Item>['values'] }>((a, b) => (Predicate.isString(a.value) && Predicate.isString(b.value) ? Number.sign(collator.compare(a.value, b.value)) : byValue(a.values, b.values))),
                      ({ values }) => Option.map(toPresent(values[name]), (value) => ({ values, value })),
                  )
                : order(Order.Number, ({ values }) =>
                      encodeText(values, name).pipe(
                          Option.filter(Predicate.isString),
                          Option.flatMap((value) => Option.fromUndefinedOr(options.get(value)?.rank)),
                      ),
                  );
        };

        const arrange = ({ items, total }: Source<Item>, requestedQuery: CollectionQuery, messages: ReturnType<typeof texts>) => {
            const isServed = total !== undefined;
            const query = requestedQuery.reconcile(schema);
            const format = Format.of(messages.locale);
            const { entriesById, entries, still, listAncestors } = indexItems(items);
            const { where, text, order = [], limit, offset = 0 } = record.decode(query.request);
            const isFiltered = where !== undefined || text !== undefined;
            const matches = isServed || text === undefined ? undefined : new Map(getSearch(messages)(entries, text).map(({ item, ranges }, rank) => [item.id, { rank, ranges }] as const));
            const passes = isServed || where === undefined ? undefined : record.matches(where);
            const matching = matches === undefined && passes === undefined ? entries : entries.filter(({ id, values }) => matches?.has(id) !== false && passes?.(values) !== false);
            const ancestors = isTree && matching !== entries ? new Set(matching.flatMap(({ id }) => listAncestors(id))) : undefined;
            const visible = ancestors === undefined ? matching : entries.filter(({ id }) => ancestors.has(id));
            const bySearch = matches !== undefined && query.sort.length === 0 ? [Order.mapInput(Order.Number, ({ id, index }: Entry<Item>) => matches.get(id)?.rank ?? index)] : [];
            const orders = isServed ? [] : [...order.map((term) => orderBy(term, messages.locale)), ...bySearch];
            const siblings = Map.groupBy(orders.length === 0 ? visible : Array.sort(visible, Order.combineAll(orders)), ({ list }) => list);
            const roots = siblings.get('') ?? [];
            const pageEntries = limit === undefined || isServed ? roots : roots.slice(offset, offset + limit);
            const listRows = (level: readonly Entry<Item>[], list: string): readonly Row<Item>[] =>
                level.flatMap(({ id, item, depth, isBranch }, index) => {
                    const isCollapsed = isBranch && !isFiltered && query.isCollapsed(id);
                    return [{ id, item, list, depth, position: index + 1, count: level.length, expanded: isBranch ? !isCollapsed : null }, ...(isBranch && !isCollapsed ? listRows(siblings.get(id) ?? [], id) : [])];
                });
            const readGroup = (entry: Entry<Item>, { field, by }: NonNullable<CollectionQuery['group']>) =>
                (by === undefined ? Option.none() : Option.flatMap(toPresent(entry.values[field]), (value) => toBucket(value, by, format))).pipe(
                    Option.orElse(() =>
                        encodeText(entry.values, field).pipe(
                            Option.filter(Predicate.isString),
                            Option.filter((value) => value !== ''),
                            Option.map((value) => ({ value, title: formatField(entry, field, messages) })),
                        ),
                    ),
                    Option.getOrElse(() => ({ value: '', title: messages.none })),
                );
            const grouping = query.group;
            const control = grouping === null ? undefined : fields[grouping.field]?.control;
            const groupedEntries = grouping === null ? [] : pageEntries.map((entry) => ({ entry, group: readGroup(entry, grouping) }));
            const entriesByGroup = Map.groupBy(groupedEntries, ({ group }) => group.value);
            const titles = new Map([...(control?._tag === 'Choice' ? control.options : []), ...groupedEntries.map(({ group }) => group)].map((group) => [group.value, group.title] as const));
            const groups = query.group === null ? [{ id: '', label: null, level: pageEntries }] : [...titles].map(([id, label]) => ({ id, label, level: (entriesByGroup.get(id) ?? []).map(({ entry }) => entry) }));
            const lists = groups.map(({ id, label, level }) => ({ id, title: label, count: level.length, chunks: chunkRows(query.group !== null && query.isCollapsed(id) ? [] : listRows(level, id)) }));
            const idsByList: Record.ReadonlyRecord<string, readonly string[]> = {
                '': [],
                ...Record.fromEntries(entries.filter(({ isBranch }) => isBranch).map(({ id }) => [id, []] as const)),
                ...Record.fromEntries(Array.fromIterable(siblings).map(([list, level]) => [list, level.map(({ id }) => id)] as const)),
                ...(query.group !== null && Record.fromEntries(groups.map((group) => [group.id, group.level.map(({ id }) => id)] as const))),
            };
            const rows = lists.flatMap(({ chunks }) => chunks.flatMap((chunk) => chunk.rows));
            return {
                query,
                lists,
                rows,
                ids: rows.map(({ id }) => id),
                selectable: rows.filter(({ id }) => !HashSet.has(still, id)).map(({ id }) => id),
                still,
                rowsById: new Map(rows.map((row) => [row.id, row] as const)),
                entriesById,
                idsByList,
                total: isServed ? total : matching.length,
                isFiltered,
                reveal: (id: string) => {
                    const path = listAncestors(id);
                    const expanded = path.slice(1).reduce((next, parent) => next.toggleCollapsed(parent, false), query);
                    const root = path.at(-1);
                    const { page } = query;
                    return page === null || isServed
                        ? expanded
                        : expanded.with({
                              page: {
                                  ...page,
                                  number:
                                      Math.floor(
                                          Number.max(
                                              0,
                                              roots.findIndex((entry) => entry.id === root),
                                          ) / page.size,
                                      ) + 1,
                              },
                          });
                },
                findRanges: (id: string, name: string) => matches?.get(id)?.ranges(name) ?? [],
            };
        };
        const getCache = Function.memoize((_items: readonly Item[]) => MutableRef.make<{ readonly inputs: readonly [Source<Item>['total'], CollectionQuery, ReturnType<typeof texts>]; readonly arrangement: ReturnType<typeof arrange> } | undefined>(undefined));
        const arrangeCached = (source: Source<Item>, query: CollectionQuery, messages: ReturnType<typeof texts>) => {
            const cache = getCache(source.items);
            const inputs = [source.total, query, messages] as const;
            const previous = MutableRef.get(cache);
            const arrangement = previous !== undefined && Equal.equals(previous.inputs, inputs) ? previous.arrangement : arrange(source, query, messages);
            MutableRef.set(cache, { inputs, arrangement });
            return arrangement;
        };

        const Props = Schema.Struct({
            label: Schema.String,
            items: Schema.declare((value): value is readonly Item[] => Array.isArray(value)).pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'items come from the parent'), encode: SchemaGetter.succeed(null) })),
            total: Schema.UndefinedOr(Schema.NullOr(Schema.Int)),
            ...Struct.Record(['hasItemAction', 'hasLinks', 'isMovable', 'hasOwnLists', 'isSelectable'], Schema.Boolean),
            capacity: Schema.UndefinedOr(Schema.Union([Schema.Int, Schema.Record(Schema.String, Schema.Int)])),
            dragType: Schema.UndefinedOr(Schema.String),
            accept: Schema.UndefinedOr(Schema.Array(Schema.String)),
            canDrop: Schema.declare((value): value is CanDrop<Item> => Predicate.isFunction(value)).pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'rules come from the parent'), encode: SchemaGetter.succeed(null) }), Schema.UndefinedOr),
            query: Schema.UndefinedOr(CollectionQuery),
            selected: Schema.UndefinedOr(Schema.HashSet(Schema.String)),
            current: Schema.UndefinedOr(Schema.String),
        });

        const rulesFor = Function.memoize(DragPlacement.of);
        const readBoard = ({ entriesById, idsByList, query, still }: ReturnType<typeof arrange>, { accept, capacity, dragType, hasOwnLists, selected }: typeof Props.Type, { refused, selection }: typeof State.Type): typeof DragPlacement.Board.Type => {
            const lists = query.group === null ? idsByList : Record.remove(idsByList, '');
            const limit = (id: string) => (Predicate.isNumber(capacity) ? capacity : capacity?.[id]);
            const shared = { operations: ['move'] as const, ...(accept !== undefined && { accept: [...accept, dragType ?? ''] }), ...(hasOwnLists && { accept: [] }) };
            return {
                lists,
                selected: selected ?? selection.selected,
                still,
                zones: children === undefined ? Record.map(lists, (_, id) => ({ ...shared, capacity: limit(id) })) : { '': { ...shared, indent: treeIndent } },
                closed: HashSet.fromIterable(Record.keys(lists).filter((id) => id !== '' && query.isCollapsed(id))),
                ...(dragType !== undefined && { types: Record.fromEntries(Array.fromIterable(entriesById.keys()).map((id) => [id, dragType] as const)) }),
                refused,
            };
        };

        const moveSelection = (board: typeof DragPlacement.Board.Type, ids: readonly string[]) =>
            Array.findFirst(ids, (id) => board.selected !== undefined && HashSet.has(board.selected, id)).pipe(
                Option.flatMap((id) => rulesFor(board).payload(id)),
                Option.map((payload) => {
                    const list = payload.from ?? '';
                    const siblings = board.lists[list] ?? [];
                    const moving = new Set(payload.ids);
                    const remaining = siblings.filter((id) => !moving.has(id));
                    return {
                        payload,
                        list,
                        remaining,
                        index: Number.max(
                            0,
                            siblings.findIndex((id) => moving.has(id)),
                        ),
                        count: remaining.length + 1,
                    };
                }),
            );

        const moveItems = (items: readonly Item[], { idsByList, entriesById }: ReturnType<typeof arrange>, { ids, list, before }: Pick<CollectionMove<Item>, 'ids' | 'list' | 'before'>): readonly Item[] => {
            const movedIds = new Set(ids);
            const movedItems = ids.flatMap((id) => Array.fromNullishOr(entriesById.get(id)).map(({ item }) => item));
            const insert = (level: readonly Item[]): readonly Item[] => {
                const siblings = new Set(idsByList[list]);
                const last = before === null ? level.findLastIndex((item) => siblings.has(readKey(item))) : -1;
                const index = before === null ? last + 1 : level.findIndex((item) => readKey(item) === before);
                return level.toSpliced(index === -1 || (before === null && last === -1) ? level.length : index, 0, ...movedItems);
            };
            const rebuild = (level: readonly Item[], parent: string): readonly Item[] => {
                const remaining = level.filter((item) => !movedIds.has(readKey(item))).map((item) => Option.match(readChildren(item), { onNone: () => item, onSome: (nested) => children?.replace(rebuild(nested, readKey(item)), item) ?? item }));
                return parent === (children === undefined ? '' : list) ? insert(remaining) : remaining;
            };
            return rebuild(items, '');
        };

        const readSelection = ({ entriesById, query, total }: ReturnType<typeof arrange>, selected: HashSet.HashSet<string>, isAllMatching: boolean): CollectionSelection<Item> => ({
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
            ...QueryKey.fields,
            Selected: { selection: Schema.declare((value): value is CollectionSelection<Item> => Predicate.hasProperty(value, 'ids')) },
            Opened: { item: Schema.declare((value): value is Item => value !== undefined) },
            ChangedCurrent: { id: Schema.String },
            Ended: {},
            Moved: { move: Schema.declare((value): value is CollectionMove<Item> => Predicate.hasProperty(value, 'before')) },
        });

        const Rows = Html.component({ name: 'Collection', props: Props, model: State, message: Message, events: Events, shares: { key: QueryKey, value: ({ model, props }) => props.query ?? model.query, schema: CollectionQuery, receives: ['Queried'] }, reads: Localized.reads }).make({
            init: ({ props: { query = CollectionQuery.empty, current } }) => ({ query, selection: ListSelection.empty, isAllMatching: false, current: current ?? null, focus: { id: undefined, request: 0 }, drag: undefined, refused: [], followsEnd: true }),
            onPropsChange: (props, previous) => {
                const current = props.current === previous.current ? undefined : props.current;
                return props.items === previous.items ? UndefinedOr.map(current, (id) => Message.ChangedCurrent({ id })) : Message.Reconciled({ previous: indexItems(previous.items).entriesById.keys().toArray(), current });
            },
            update: ($, message) => {
                const { props, model } = $;
                const arrangement = arrangeCached(props, props.query ?? model.query, texts($.reads.locale));
                const { query, ids } = arrangement;
                const isDisabledId = (id: string) => HashSet.has(arrangement.still, id);
                const selection = props.selected === undefined ? model.selection : ListSelection.make({ ...model.selection, selected: props.selected });
                const select = (event: typeof ListSelection.Event.Type, changes: Partial<typeof State.Type> = {}) => {
                    const next = selection.transition(event, { ids, behavior: 'toggle', isLocked: isDisabledId, exists: (id) => arrangement.entriesById.has(id) || props.total !== undefined });
                    const isAllMatching = changes.isAllMatching ?? model.isAllMatching;
                    const isUnchanged = Equal.equals(next.selected, selection.selected) && isAllMatching === model.isAllMatching;
                    return $.evolve({ ...changes, selection: next }).emit(...(isUnchanged ? [] : [Events.Selected({ selection: readSelection(arrangement, next.selected, isAllMatching) })]));
                };
                const changeQuery = (next: CollectionQuery, changes: Partial<typeof State.Type> = {}, previous?: readonly string[]) => {
                    const clear = model.isAllMatching && !Equal.equals(next.request, query.request);
                    const state = { ...changes, query: next, ...(clear && { isAllMatching: false, selection: ListSelection.empty }) };
                    const update = previous === undefined || clear ? $.evolve(state) : select(ListSelection.Event.Reconciled({ previous }), state);
                    return update.emit(...(Equal.equals(next, query) ? [] : [Events.Queried({ query: next })]));
                };
                const requestFocus = (id: string) => ({ current: id, focus: { id, request: model.focus.request + 1 } });
                const move = (action: { readonly event: typeof DragDrop.Event.Type } | { readonly index: number }) => {
                    const board = readBoard(arrangement, props, model);
                    const originOf = (payload: typeof DragPlacement.Payload.Type) => Option.flatMap(Array.head(payload.ids), (id) => rulesFor(board).origin(payload, id));
                    const findDestination = (place: typeof DragPlacement.Place.Type): Option.Option<Pick<CollectionMove<Item>, 'list' | 'before'>> =>
                        DragPlacement.Place.match(place, { Between: ({ list, before }) => Option.some({ list, before }), On: ({ id }) => Option.some({ list: id, before: null }).pipe(Option.filter(({ list }) => !arrangement.entriesById.has(list))), At: () => Option.none() });
                    const describeDrag = (step: (typeof Drag.Type)['step'], payload: typeof DragPlacement.Payload.Type, place: Option.Option<typeof DragPlacement.Place.Type>, refusal?: typeof DragPlacement.Refusal.Type): typeof Drag.Type => {
                        const positionAt = Option.flatMap(place, (target) => DragPlacement.position(board.lists, { payload, place: target, operation: 'move' }));
                        const { position, count } = Option.getOrElse(positionAt, () => ({ position: 0, count: 0 }));
                        return { step, ids: payload.ids, list: Option.match(Option.flatMap(place, findDestination), { onNone: () => payload.from ?? '', onSome: ({ list }) => list }), position, count, refusal, origin: model.drag?.origin };
                    };
                    const findRefusal = (payload: typeof DragPlacement.Payload.Type, list: string) =>
                        Array.findFirst(payload.ids, (id) =>
                            Option.fromUndefinedOr(arrangement.entriesById.get(id)).pipe(
                                Option.map(({ item }) => props.canDrop?.(item, { list }) ?? true),
                                Option.filter((answer) => answer !== true),
                                Option.map((answer) => DragPlacement.Refusal.cases.Refused.make({ reason: Predicate.isString(answer) ? answer : '' })),
                            ),
                        );
                    const drop = (payload: typeof DragPlacement.Payload.Type, place: typeof DragPlacement.Place.Type) => {
                        const isUnchanged = Option.exists(
                            Option.orElse(Option.fromUndefinedOr(model.drag?.origin), () => originOf(payload)),
                            (origin) => DragPlacement.isSame(origin, place),
                        );
                        const destination = Option.filter(findDestination(place), ({ list }) => !isUnchanged && Option.isNone(findRefusal(payload, list)) && Option.isNone(rulesFor(board).refusal(payload, place)));
                        return Option.match(destination, {
                            onNone: () => $.evolve({ drag: undefined, refused: [] }),
                            onSome: ({ list, before }) =>
                                $.evolve({ drag: props.hasOwnLists || Record.has(board.lists, list) ? { ...describeDrag('dropped', payload, Option.some(place)), origin: undefined } : undefined, refused: [] }).emit(
                                    Events.Moved({ move: { ids: payload.ids, from: payload.from, list, before, items: Record.has(board.lists, list) ? moveItems(props.items, arrangement, { ids: payload.ids, list, before }) : props.items } }),
                                ),
                        });
                    };
                    const refuse = (payload: typeof DragPlacement.Payload.Type) =>
                        props.canDrop === undefined
                            ? []
                            : Map.groupBy(rulesFor(board).places(payload).flat().filter(DragPlacement.Place.guards.Between), ({ list }) => list)
                                  .entries()
                                  .flatMap(([list, places]) => Option.match(findRefusal(payload, list), { onNone: () => [], onSome: (refusal) => places.map((place) => ({ place, refusal })) }))
                                  .toArray();
                    return 'event' in action
                        ? DragDrop.Event.match(action.event, {
                              Lifted: ({ payload }) => {
                                  const origin = props.hasOwnLists ? Option.none() : originOf(payload);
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
                          })
                        : Option.match(moveSelection(board, ids), { onNone: () => $.model, onSome: ({ list, payload, remaining }) => drop(payload, DragPlacement.Place.cases.Between.make({ list, before: remaining[action.index] ?? null })) });
                };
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
                        const hasFocusableRows = props.isSelectable || props.hasItemAction || isTree;
                        const [first] = hasFocusableRows ? arrangeCached(props, cleared, texts($.reads.locale)).rows : [];
                        return first === undefined ? changeQuery(cleared).run(Command.asNoop(HtmlCommand.Focus.make({ ref: SearchRef }))) : changeQuery(cleared, requestFocus(first.id)).emit(...reportCurrent(first.id));
                    },
                    Reconciled: ({ previous, current }) => (current === undefined ? select(ListSelection.Event.Reconciled({ previous })) : changeQuery(arrangement.reveal(current), { current }, previous)),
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
                    ChangedCurrent: ({ id }) => changeQuery(arrangement.reveal(id), { current: id }),
                    RequestedFocus: ({ id }) => changeQuery(arrangement.reveal(id), requestFocus(id)).emit(...reportCurrent(id)),
                    Dragged: move,
                    MovedSelection: move,
                    FollowChanged: ({ followsEnd }) => $.evolve({ followsEnd }),
                    ChangedEndVisibility: ({ isVisible }) => $.emit(...(isVisible ? [Events.Ended()] : [])),
                });
            },
            parts: (p, model) => {
                const { props } = p;
                const messages = texts(p.reads.locale);
                const arrangement = arrangeCached(props, props.query ?? model.query, messages);
                const { query, rowsById } = arrangement;
                const selected = props.selected ?? model.selection.selected;
                const isSelected = (id: string) => model.isAllMatching !== HashSet.has(selected, id);
                const isPressable = props.isSelectable || props.hasItemAction;
                const isInteractive = isPressable || isTree;
                const isRightToLeft = Locale.directionOf(messages.locale) === 'rtl';
                const entryTitle = Function.memoize((entry: Entry<Item>) => formatField(entry, titleField, messages));
                const getLabel = (id: string) => UndefinedOr.match(arrangement.entriesById.get(id), { onUndefined: () => arrangement.lists.find((list) => list.id === id)?.title ?? '', onDefined: (entry) => entryTitle(entry) });
                const readBranchKey = (id: string) => (event: Html.KeyPayload) => {
                    const row = rowsById.get(id);
                    const { inward, outward } = isRightToLeft ? { inward: 'ArrowLeft', outward: 'ArrowRight' } : { inward: 'ArrowRight', outward: 'ArrowLeft' };
                    const child = arrangement.idsByList[id]?.[0];
                    const expand = row?.expanded === false ? Message.Queried({ query: query.toggleCollapsed(id, false) }) : undefined;
                    const enter = row?.expanded === true && child !== undefined ? Message.RequestedFocus({ id: child }) : undefined;
                    const collapse = row?.expanded === true ? Message.Queried({ query: query.toggleCollapsed(id, true) }) : undefined;
                    const leave = row !== undefined && row.depth > 0 ? Message.RequestedFocus({ id: row.list }) : undefined;
                    return Record.get({ [inward]: expand ?? enter, [outward]: collapse ?? leave }, event.key).pipe(Option.getOrUndefined);
                };
                const canReorder = props.isMovable && !props.hasOwnLists && !arrangement.isFiltered && query.sort.length === 0;
                const board = props.isMovable ? readBoard(arrangement, props, model) : undefined;
                const movable = canReorder && board !== undefined ? Option.getOrUndefined(moveSelection(board, arrangement.ids)) : undefined;
                return {
                    label: props.label,
                    messages,
                    query,
                    title: titleField,
                    lists: arrangement.lists,
                    rows: arrangement.rows,
                    rowsById,
                    current: rowsById.has(model.current ?? '') ? model.current : (arrangement.rows[0]?.id ?? null),
                    isInteractive,
                    isFiltered: arrangement.isFiltered,
                    total: arrangement.total,
                    selection: readSelection(arrangement, selected, model.isAllMatching),
                    hidden: arrangement.entriesById.keys().reduce((count, id) => (isSelected(id) && !rowsById.has(id) ? count + 1 : count), 0),
                    formatField: (id: string, name: string) => UndefinedOr.match(arrangement.entriesById.get(id), { onUndefined: () => [], onDefined: (entry) => SearchMatcher.segments(name === titleField ? entryTitle(entry) : formatField(entry, name, messages), arrangement.findRanges(id, name)) }),
                    getItem: (id: string) => arrangement.entriesById.get(id)?.item,
                    getLabel,
                    ids: arrangement.selectable,
                    movable,
                    drag: model.drag,
                    container: p.part('div', (b) => {
                        const element = b.attr('data-interactive', isPressable ? '' : undefined).style({ '--indent': `${treeIndent}px` });
                        return board === undefined ? element : element.onMount(DragDrop({ ...board, disabled: !canReorder && !props.hasOwnLists }).pipe(Mount.map((event) => Message.Dragged({ event }))));
                    }),
                    dragHandle: p.part('button', (b, id: string) => b.attrs({ type: 'button', 'aria-label': messages.move({ label: getLabel(id) }), [DragDrop.handle]: '', [RovingFocus.widget]: 'inner' })),
                    moveTrigger: p.part('button', (b, index: number) => b.on('click', Message.MovedSelection({ index }))),
                    movePosition: p.part('select', (b, index: number) => b.value(`${index}`).on('change', ({ value }) => Message.MovedSelection({ index: globalThis.Number(value) }))),
                    root: p.part(containerTags, (b, axis?: 'inline' | 'block') =>
                        b
                            .attrs({ [DragDrop.zone]: props.isMovable && !props.hasOwnLists && query.group === null ? '' : undefined, 'aria-label': props.label })
                            .onMount(
                                RovingFocus({ current: model.current ?? undefined, typeahead: true, order: axis && { groups: [arrangement.ids], axis }, focus: model.focus.id === undefined ? undefined : { ...model.focus, id: model.focus.id } }).pipe(
                                    Mount.map((event) => RovingFocus.Event.match(event, { Moved: Message.Moved, Picked: Message.Picked, Toggled: ({ id, shift }) => Message.Selected({ event: ListSelection.ofPress(id, { shift }, { behavior: 'toggle' }) }), RequestedScroll: ({ id }) => Message.RequestedFocus({ id }) })),
                                ),
                            )
                            .forward((node) => {
                                const { role = '' } = node.elementAttrs;
                                return node.attrs({ ...(isTree && role === 'grid' && { role: 'treegrid' }), 'aria-multiselectable': props.isSelectable && selectionRoles.has(role) ? 'true' : undefined });
                            }),
                    ),
                    list: p.part(containerTags, (b, id: string) => b.attrs({ [DragDrop.zone]: props.isMovable ? id : undefined, 'data-drop': model.drag?.step === 'moved' && model.drag.list === id ? '' : undefined, 'aria-label': getLabel(id) === '' ? undefined : getLabel(id) })),
                    chunk: p.part(containerTags, (b, rows: Array.NonEmptyReadonlyArray<Row<Item>>) => b.attrs({ role: 'presentation', 'aria-label': undefined }).style({ '--row-count': `${rows.length}`, '--first-row': `${rows[0].position}` })),
                    row: p.part(rowTags, (b, id: string) => {
                        const row = rowsById.get(id);
                        const isDisabled = arrangement.entriesById.get(id)?.disabled ?? false;
                        const element = b
                            .attrs({
                                'aria-label': isInteractive ? getLabel(id) : undefined,
                                [RovingFocus.item]: isInteractive ? id : undefined,
                                [DragDrop.item]: props.isMovable ? id : undefined,
                                'aria-current': props.current === id ? 'true' : undefined,
                                'aria-disabled': isDisabled === false ? undefined : 'true',
                                'aria-description': Predicate.isString(isDisabled) ? isDisabled : undefined,
                                'data-selected': isSelected(id) ? '' : undefined,
                                'data-current': model.current === id ? '' : undefined,
                            })
                            .forward((node) => {
                                const { role = '' } = node.elementAttrs;
                                const selectable = props.isSelectable && selectionRoles.has(role) ? node.attr('aria-selected', `${isSelected(id)}`) : node;
                                return isTree && role === 'row' && row !== undefined
                                    ? selectable.attrs({ 'aria-level': `${row.depth + 1}`, 'aria-posinset': `${row.position}`, 'aria-setsize': `${row.count}`, 'aria-expanded': row.expanded === null ? undefined : `${row.expanded}` }).on('keydown', readBranchKey(id), { preventDefault: true })
                                    : selectable;
                            });
                        return isPressable && !props.hasLinks ? element.on('click', ({ shift, ctrl, meta, pointerType }) => Message.Pressed({ id, shift, ctrl, meta, pointerType })) : element;
                    }),
                    expandButton: p.part('button', (b, id: string) => {
                        const isCollapsed = !(rowsById.get(id)?.expanded ?? !query.isCollapsed(id));
                        return b.attrs({ type: 'button', 'aria-expanded': `${!isCollapsed}`, 'aria-label': messages[isCollapsed ? 'expand' : 'collapse']({ label: getLabel(id) }), [RovingFocus.widget]: 'inner' }).on('click', Message.Queried({ query: query.toggleCollapsed(id) }));
                    }),
                    checkbox: p.part('button', (b, ids: readonly string[], label: string) => {
                        const count = ids.filter(isSelected).length;
                        const checked = count > 0 && count === ids.length;
                        return b.attrs({ role: 'checkbox', type: 'button', 'aria-label': label, 'aria-checked': count > 0 && !checked ? 'mixed' : `${checked}`, 'data-checked': checked ? '' : undefined, [RovingFocus.widget]: 'inner' }).on('click', Message.Selected({ event: ListSelection.Event.Toggled({ ids }) }));
                    }),
                    allMatchingButton: p.part('button', (b, isAllMatching: boolean) => b.on('click', Message.SelectedResults({ isAllMatching }))),
                    rowTrigger: p.part(triggerTags, (b, id: string) => b.on('click', Message.RequestedFocus({ id }))),
                    queryTrigger: p.part(triggerTags, (b, next: QueryChange) => b.on('click', () => Message.Queried({ query: Predicate.isFunction(next) ? next(query) : next }))),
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
                    scroller: p.part('div', (b) => (isInteractive ? b : b.attrs({ tabindex: '0', role: 'group', 'aria-label': props.label })).onMount(FollowEnd({ followsEnd: model.followsEnd }).pipe(Mount.map((followsEnd) => Message.FollowChanged({ followsEnd }))))),
                    endButton: p.part('button', (b) => b.on('click', Message.FollowChanged({ followsEnd: true }))),
                    endSentinel: p.part('div', (b) => b.onMount(HtmlMount.OnScreen({ rootMargin: '100%' }).pipe(Mount.map((isVisible) => Message.ChangedEndVisibility({ isVisible }))))),
                };
            },
        });
        const DecoratedRows = Part(Rows);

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
                    hasItemAction: itemAction !== undefined,
                    hasLinks: source.rows.some((item) => Option.isSome(readHref(item))),
                    isSelectable,
                    isMovable: onMove !== undefined,
                    hasOwnLists: layout?.labelList !== undefined,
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
                    const { messages, selection, lists, rows, rowsById, isInteractive } = parts;
                    const format = Format.of(messages.locale);
                    const sharedMessages = Localized.text(messages.locale);
                    const text = (id: string, name: string) => parts.formatField(id, name).map(({ text: piece, matched }, index) => (matched ? h.mark.key(`${index}`).children(piece) : piece));
                    const item = (id: string): View.Input<Msg, R> => UndefinedOr.match(parts.getItem(id), { onUndefined: () => undefined, onDefined: (value) => draw?.(value, (name) => text(id, name)) ?? text(id, titleField) });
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
                    const collection: Collection<Item, Msg, R> = { ...parts, fields, controls, item, text };
                    const button = (name: string) => Part(h.button, 'button', { size: 's', variant: 'ghost' }).attrs({ type: 'button', 'data-collection': name });
                    const isGrouped = parts.query.group !== null;
                    const visibleLists = lists.filter(({ count }) => groups === 'beside' || count > 0);
                    const roles = isInteractive ? ({ root: 'grid', list: 'rowgroup', heading: 'row', row: 'row', cell: 'gridcell' } as const) : ({ root: isGrouped ? 'group' : 'list', list: 'list', heading: undefined, row: 'listitem', cell: undefined } as const);
                    const renderRow = ({ id, depth }: Row<Item>) =>
                        parts
                            .row(
                                h.div
                                    .key(id)
                                    .attr('role', roles.row)
                                    .style({ '--depth': `${depth}` }),
                                id,
                            )
                            .children(h.div.attrs({ class: 'part-Collection-cell', role: roles.cell }).children(controls(id), h.div.key('item').class('part-Collection-item').children(item(id))));
                    const renderChunks = ({ chunks }: (typeof lists)[number]) => chunks.map((chunk) => parts.chunk(h.div.key(chunk.id), chunk.rows).children(chunk.rows.map(renderRow)));
                    const renderLists = () =>
                        visibleLists.map((list) => {
                            const limit = Predicate.isNumber(capacity) ? capacity : capacity?.[list.id];
                            const count = limit === undefined ? format.number(list.count) : messages.full({ count: list.count, capacity: limit });
                            const heading = h.div
                                .key(`heading:${list.id}`)
                                .attrs({ class: 'part-Collection-heading', role: roles.heading, 'data-full': limit !== undefined && list.count >= limit ? '' : undefined })
                                .children(h.div.attr('role', roles.cell).children(groups === 'stacked' ? parts.expandButton(h.button, list.id) : undefined, h.span.class('part-Collection-title').children(list.title ?? ''), h.span.class('part-Collection-count').children(count)));
                            const body =
                                list.count === 0
                                    ? [
                                          h.div
                                              .key('empty')
                                              .attrs({ class: 'part-Collection-emptyList', role: roles.row })
                                              .children(h.div.attr('role', roles.cell).children(empty?.label ?? messages.empty)),
                                      ]
                                    : renderChunks(list);
                            const group = h.div.key(list.id).class('part-Collection-group');
                            return isInteractive ? parts.list(group.attr('role', roles.list), list.id).children(heading, body) : group.children(heading, parts.list(h.div.attr('role', roles.list), list.id).children(body));
                        });
                    const renderRows = lanes === undefined ? () => lists.flatMap(renderChunks) : () => rows.map(renderRow);
                    const isEmpty = rows.length === 0 && visibleLists.every(({ count }) => count === 0);
                    const emptyBox = h.div.key('empty').class('part-Collection-empty');
                    const emptyList = isGrouped ? emptyBox : parts.list(emptyBox, '');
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
                    const drawList = () =>
                        parts
                            .root(
                                h.div
                                    .key('rows')
                                    .attrs({ role: roles.root, 'data-groups': isGrouped ? groups : undefined, 'data-lanes': lanes === undefined ? undefined : `${lanes}` })
                                    .style(lanes === undefined ? {} : { '--lanes': `${lanes}` }),
                            )
                            .children(isGrouped ? renderLists() : renderRows());
                    const drawEntries = (): View.Input<Msg, R> => (layout === undefined ? drawList() : layout.draw(h, collection));
                    const drawRows = (): View.Input<Msg, R> =>
                        anchor === 'end' ? [parts.scroller(h.div.key('scroller')).children(h.div.children(drawEntries())), parts.followsEnd ? undefined : parts.endButton(button('scroll-to-end').class('part-Collection-scrollToEnd')).children(sharedMessages.scrollToEnd)] : drawEntries();
                    const count = selection.count ?? 0;
                    const hasSelection = isSelectable && (selection.except !== null || selection.ids.size > 0);
                    const resultCount = parts.total ?? 0;
                    return parts.container(Part(h.div, 'stack', look)).children(
                        search === undefined && filters === undefined
                            ? undefined
                            : h.div
                                  .key('bar')
                                  .class('part-Collection-bar')
                                  .children(
                                      search === undefined
                                          ? undefined
                                          : Part(h.div, 'inputGroup')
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
                        isEmpty && groups === 'stacked' && layout?.labelList === undefined ? emptyList.children(...emptyContent) : drawRows(),
                        more?._tag === 'Available' ? parts.endSentinel(h.div.key(`end:${rows.length}`)) : undefined,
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
                            .children(parts.isFiltered ? sharedMessages.results(parts.total ?? rows.length) : ''),
                    );
                },
            });
        };
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Collection };
