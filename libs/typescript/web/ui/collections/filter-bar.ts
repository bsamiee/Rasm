import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import type { RecordFields } from '@rasm/records/fields';
import { Array, DateTime, Equal, Function, Match, Option, Predicate, Record, Schema, SchemaGetter } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Popover } from 'effect/ui/kit';
import { CollectionQuery } from '#/collections/query';
import { QueryKey } from '#/collections/query-key';
import { InputChoice } from '#/input/choice';
import { SchemaInput } from '#/input/schema-input';
import { InputSelect } from '#/input/select';
import { Localized } from '#/localized';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const FilterPopover = Part(Popover, 'FilterBar');

const texts = translate(
    'en',
    {
        filters: 'Filters',
        add: 'Add filter',
        match: 'Match',
        all: 'All conditions',
        any: 'Any condition',
        condition: 'Condition',
        yes: 'Yes',
        no: 'No',
        from: 'From',
        to: 'To',
        value: 'Value',
        pause: ({ label }: { readonly label: string }) => `Pause “${label}”`,
        remove: ({ label }: { readonly label: string }) => `Remove “${label}”`,
        duplicate: 'Duplicate',
        apply: 'Apply',
        field: 'Field',
        paused: 'paused',
        is: 'Is',
        isNot: 'Is not',
        range: 'Is between',
        isEmpty: 'Is empty',
        isPresent: 'Is not empty',
        includes: ({ label, values }: { readonly label: string; readonly values: readonly string[] }, format: Format) => `${label} is ${format.list(values, { type: 'disjunction' })}`,
        excludes: ({ label, values }: { readonly label: string; readonly values: readonly string[] }, format: Format) => `${label} is not ${format.list(values, { type: 'disjunction' })}`,
        atLeast: ({ label, minimum }: { readonly label: string; readonly minimum: string }) => `${label} from ${minimum}`,
        atMost: ({ label, maximum }: { readonly label: string; readonly maximum: string }) => `${label} up to ${maximum}`,
        between: ({ label, minimum, maximum }: { readonly label: string; readonly minimum: string; readonly maximum: string }) => `${label} from ${minimum} to ${maximum}`,
        empty: ({ label }: { readonly label: string }) => `${label} is empty`,
        present: ({ label }: { readonly label: string }) => `${label} is not empty`,
    },
    {
        ar: {
            filters: 'عوامل التصفية',
            add: 'إضافة عامل تصفية',
            match: 'المطابقة',
            all: 'كل الشروط',
            any: 'أي شرط',
            condition: 'الشرط',
            yes: 'نعم',
            no: 'لا',
            from: 'من',
            to: 'إلى',
            value: 'القيمة',
            pause: ({ label }) => `إيقاف «${label}» مؤقتًا`,
            remove: ({ label }) => `إزالة «${label}»`,
            duplicate: 'تكرار',
            apply: 'تطبيق',
            field: 'الحقل',
            paused: 'متوقف مؤقتًا',
            is: 'يساوي',
            isNot: 'لا يساوي',
            range: 'بين',
            isEmpty: 'فارغ',
            isPresent: 'غير فارغ',
            includes: ({ label, values }, format) => `${label}: ${format.list(values, { type: 'disjunction' })}`,
            excludes: ({ label, values }, format) => `${label} ليس ${format.list(values, { type: 'disjunction' })}`,
            atLeast: ({ label, minimum }) => `${label} من ${minimum}`,
            atMost: ({ label, maximum }) => `${label} حتى ${maximum}`,
            between: ({ label, minimum, maximum }) => `${label} من ${minimum} إلى ${maximum}`,
            empty: ({ label }) => `${label} فارغ`,
            present: ({ label }) => `${label} غير فارغ`,
        },
        fa: {
            filters: 'فیلترها',
            add: 'افزودن فیلتر',
            match: 'تطبیق',
            all: 'همهٔ شرط‌ها',
            any: 'هر یک از شرط‌ها',
            condition: 'شرط',
            yes: 'بله',
            no: 'خیر',
            from: 'از',
            to: 'تا',
            value: 'مقدار',
            pause: ({ label }) => `توقف «${label}»`,
            remove: ({ label }) => `حذف «${label}»`,
            duplicate: 'تکثیر',
            apply: 'اعمال',
            field: 'فیلد',
            paused: 'متوقف',
            is: 'برابر است با',
            isNot: 'برابر نیست با',
            range: 'بین',
            isEmpty: 'خالی است',
            isPresent: 'خالی نیست',
            includes: ({ label, values }, format) => `${label}: ${format.list(values, { type: 'disjunction' })}`,
            excludes: ({ label, values }, format) => `${label} غیر از ${format.list(values, { type: 'disjunction' })}`,
            atLeast: ({ label, minimum }) => `${label} از ${minimum}`,
            atMost: ({ label, maximum }) => `${label} تا ${maximum}`,
            between: ({ label, minimum, maximum }) => `${label} از ${minimum} تا ${maximum}`,
            empty: ({ label }) => `${label} خالی است`,
            present: ({ label }) => `${label} خالی نیست`,
        },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

type Condition = CollectionQuery['conditions'][number];

const Operator = Schema.Literals(['is', 'isNot', 'range', 'isEmpty', 'isPresent']);

const Draft = Schema.Struct({ index: Schema.NullOr(Schema.Int), field: Schema.String, operator: Operator, values: Schema.Array(Schema.Unknown), minimum: Schema.Unknown, maximum: Schema.Unknown });

const Message = UiSchema.TaggedEnum({ OpenedEditor: { index: Schema.NullOr(Schema.Int) }, ClosedEditor: {}, ChangedDraft: { draft: Draft }, Submitted: {}, ...QueryKey.fields });

const operators: Record.ReadonlyRecord<string, readonly (typeof Operator.Type)[]> = { Choice: ['is', 'isNot'], Flag: ['is'], Instant: ['range'], Number: ['range', 'is', 'isNot'], Text: ['is', 'isNot'] };

const parentValue = <A>(isValue: (value: unknown) => value is A) => Schema.declare(isValue).pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'fields come from the parent'), encode: SchemaGetter.succeed(null) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const toInstant = (value: unknown): Option.Option<DateTime.DateTime> => (DateTime.isDateTime(value) ? Option.some(value) : Option.flatMap(Option.liftPredicate(value, Predicate.isDate), DateTime.make));

const toEndOfDay = (value: unknown, zone: DateTime.TimeZone): unknown => {
    const endInZone = (instant: DateTime.DateTime) => DateTime.endOf(DateTime.setZone(instant, zone), 'day');
    return Match.value(value).pipe(
        Match.when(DateTime.isDateTime, (instant) => (DateTime.isZoned(instant) ? endInZone(instant) : DateTime.toUtc(endInZone(instant)))),
        Match.when(Predicate.isDate, (date) => DateTime.toDateUtc(endInZone(DateTime.makeUnsafe(date)))),
        Match.orElse(Function.identity),
    );
};

const conditionField = (definition: RecordFields[string], codec: Schema.Codec<unknown, Schema.Json>) => {
    const { name, title, control, required } = definition;
    const decodeValue = Schema.decodeOption(codec);
    const encodeValue = Schema.encodeUnknownOption(codec);
    const encodeText = Schema.encodeUnknownOption(definition.text);
    const decode = (json: Schema.Json | undefined): unknown => Option.getOrNull(Option.flatMap(Option.fromNullishOr(json), decodeValue));
    const encode = (value: unknown) => (value === null || value === '' ? Option.none<Schema.Json>() : encodeValue(value));
    const choices = operators[control._tag] ?? [];
    const available: readonly (typeof Operator.Type)[] = required ? choices : [...choices, 'isEmpty', 'isPresent'];
    const listOptions = (text: ReturnType<typeof texts>) =>
        control._tag === 'Flag'
            ? [
                  { value: true, label: text.yes },
                  { value: false, label: text.no },
              ]
            : definition.options;
    const read = Function.memoize((rule: Condition['rule']) => {
        const included = CollectionQuery.isValues(rule);
        const bounds = included ? undefined : rule;
        const values = included ? rule : bounds?.not;
        const [present, absent] = included ? (['is', 'isEmpty'] as const) : (['isNot', 'isPresent'] as const);
        const comparison = values?.every(Predicate.isNull) === true ? absent : present;
        return { operator: values === undefined ? ('range' as const) : comparison, values: (values ?? []).map(decode).filter(Predicate.isNotNull), minimum: decode(bounds?.gte ?? bounds?.gt), maximum: decode(bounds?.lte ?? bounds?.lt) };
    });
    const createDraft = (index: number | null, rule?: Condition['rule']): typeof Draft.Type => ({ index, field: name, ...(rule === undefined ? { operator: available[0] ?? 'is', values: [], minimum: null, maximum: null } : read(rule)) });
    const createRule = ({ operator, values, minimum, maximum }: typeof Draft.Type, zone: DateTime.TimeZone) => {
        const included = () => Array.getSomes(values.map(encode));
        return CollectionQuery.readRule({ is: included, isNot: () => ({ not: included() }), range: () => Record.getSomes({ gte: encode(minimum), lte: encode(toEndOfDay(maximum, zone)) }), isEmpty: () => [null], isPresent: () => ({ not: [null] }) }[operator]());
    };
    const describeRule = ({ rule }: Condition, text: ReturnType<typeof texts>, format: Format, zone: DateTime.TimeZone): string => {
        const { operator, minimum, maximum, values } = read(rule);
        const options = listOptions(text);
        const formatValue = (value: unknown): string =>
            options.find((option) => Equal.equals(option.value, value))?.label ??
            Option.match(toInstant(value), { onSome: (instant) => format.date(instant, { dateStyle: 'medium', timeZone: DateTime.zoneToString(zone) }), onNone: () => (Predicate.isNumber(value) ? format.number(value) : Option.getOrElse(Option.filter(encodeText(value), Predicate.isString), () => '')) });
        const list = () => ({ label: title, values: values.map(formatValue) });
        return {
            is: () => text.includes(list()),
            isNot: () => text.excludes(list()),
            range: () =>
                Match.value({ minimum, maximum }).pipe(
                    Match.when(
                        (bounds) => bounds.minimum === null,
                        () => text.atMost({ label: title, maximum: formatValue(maximum) }),
                    ),
                    Match.when(
                        (bounds) => bounds.maximum === null,
                        () => text.atLeast({ label: title, minimum: formatValue(minimum) }),
                    ),
                    Match.orElse(() => text.between({ label: title, minimum: formatValue(minimum), maximum: formatValue(maximum) })),
                ),
            isEmpty: () => text.empty({ label: title }),
            isPresent: () => text.present({ label: title }),
        }[operator]();
    };
    return { definition, available, listOptions, createDraft, createRule, describeRule };
};

const describe = Function.memoize((schema: Parameters<typeof RecordFields>[0]) =>
    Function.memoize((fields: RecordFields) => {
        const entries = Record.values(fields);
        const byName = new Map(entries.flatMap((field) => Array.fromNullishOr(schema.fields[field.name]).map((codec) => [field.name, conditionField(field, Schema.toCodecJson(codec))] as const)));
        const options = entries.filter(({ control }) => operators[control._tag] !== undefined && !(control._tag === 'Text' && control.secret)).map(({ name, title }) => ({ value: name, label: title }));
        return { byName, options };
    }),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Props = Schema.Struct({ schema: parentValue((value): value is Parameters<typeof RecordFields>[0] => Predicate.hasProperty(value, 'fields')), fields: parentValue((value): value is RecordFields => Predicate.isObject(value)), query: CollectionQuery, timeZone: Schema.optionalKey(Schema.TimeZone) });

const Bar = Html.component({ name: 'FilterBar', props: Props, model: Schema.Struct({ draft: Schema.NullOr(Draft), isOpen: Schema.Boolean }), message: Message, events: QueryKey.Message, reads: Localized.reads }).make({
    init: () => ({ draft: null, isOpen: false }),
    update: ($, message) => {
        const { schema, fields, query, timeZone = DateTime.zoneMakeLocal() } = $.props;
        const { byName, options } = describe(schema)(fields);
        const { draft } = $.model;
        const publish = (next: CollectionQuery) => $.evolve({ isOpen: false }).emit(QueryKey.Queried({ query: next }));
        return Message.match(message, {
            OpenedEditor: ({ index }) => {
                const condition = index === null ? undefined : query.conditions[index];
                const field = byName.get(condition?.field ?? options[0]?.value ?? '');
                return field === undefined ? $.model : $.set({ draft: field.createDraft(index, condition?.rule), isOpen: true });
            },
            ClosedEditor: () => $.evolve({ isOpen: false }),
            ChangedDraft: ({ draft: next }) => $.evolve({ draft: next }),
            Submitted: () =>
                Option.fromNullishOr(draft).pipe(
                    Option.flatMap((submitted) => Option.map(byName.get(submitted.field)?.createRule(submitted, timeZone) ?? Option.none(), (rule) => ({ index: submitted.index ?? query.conditions.length, field: submitted.field, rule }))),
                    Option.match({ onNone: () => $.model, onSome: ({ index, field, rule }) => publish(query.withCondition(index, { ...query.conditions[index], field, rule })) }),
                ),
            Queried: ({ query: next }) => publish(next),
        });
    },
    view: (h, { draft, isOpen }) => {
        const { schema, fields, query, timeZone = DateTime.zoneMakeLocal() } = h.props;
        const text = texts(h.reads.locale);
        const format = Format.of(h.reads.locale ?? text.locale);
        const { byName, options: fieldOptions } = describe(schema)(fields);
        const { conditions, match } = query;
        const replace = (index: number, ...next: readonly Condition[]) => Message.Queried({ query: query.withCondition(index, ...next) });
        const triggerId = (index: number | null) => h.id('trigger', `${index ?? 'new'}`);
        const drawEditor = (current: typeof Draft.Type) => {
            const field = byName.get(current.field);
            const condition = current.index === null ? undefined : conditions[current.index];
            const change = (changes: Partial<typeof Draft.Type>) => Message.ChangedDraft({ draft: { ...current, ...changes } });
            const key = `${current.index ?? 'new'}-${current.field}`;
            const drawInput = (name: string, label: string, value: unknown, update: (value: unknown) => Partial<typeof Draft.Type>) =>
                field === undefined ? undefined : h.div.key(name).children(SchemaInput(h, { definition: field.definition, key: `${key}-${name}`, label, size: 's', value, precision: 'day', timeZone, onUpdate: (entered) => change(update(entered)), onClear: change(update(null)) }));
            const options = (field?.listOptions(text) ?? []).map((option, index) => ({ ...option, id: `${index}` }));
            const drawValues = () =>
                options.length > 0 ? InputChoice(h, { key: `${key}-values`, label: text.value, size: 's', options, multiple: true, value: current.values, onUpdate: (values) => change({ values }) }) : drawInput('value', text.value, current.values[0] ?? null, (value) => ({ values: value === null ? [] : [value] }));
            const editors = { range: () => [drawInput('minimum', text.from, current.minimum, (minimum) => ({ minimum })), drawInput('maximum', text.to, current.maximum, (maximum) => ({ maximum }))], is: () => [drawValues()], isNot: () => [drawValues()], isEmpty: () => [], isPresent: () => [] };
            return [
                condition === undefined ? InputSelect(h, { key: 'field', label: text.field, size: 's', value: current.field, options: fieldOptions, onUpdate: (name) => Message.ChangedDraft({ draft: byName.get(name)?.createDraft(null) ?? current }) }) : undefined,
                InputSelect(h, { key: 'operator', label: text.condition, size: 's', value: current.operator, options: (field?.available ?? []).map((operator) => ({ value: operator, label: text[operator] })), onUpdate: (operator) => change({ operator }) }),
                ...editors[current.operator](),
                Part(h.div.key('actions'), 'stack', { axis: 'inline', gap: '2xs' }).children(
                    Part(h.button.attr('type', 'submit'), 'button', { size: 's', variant: 'solid', tone: 'accent' }).children(text.apply),
                    condition === undefined || match === 'all' ? undefined : Button(h, { element: Part(h.button, 'button', { size: 's' }), onPress: replace(current.index ?? 0, condition, condition) }).children(text.duplicate),
                ),
            ];
        };
        return FilterPopover(h, {
            props: { open: isOpen, triggerId: draft === null ? null : triggerId(draft.index), align: 'start' },
            onEmit: {
                RequestedOpen: ({ triggerId: requested }) => {
                    const index = conditions.findIndex((_, position) => triggerId(position) === requested);
                    return Message.OpenedEditor({ index: index === -1 ? null : index });
                },
                RequestedClose: () => Message.ClosedEditor(),
                Settled: () => undefined,
            },
            view: (popover) =>
                h.div.attrs({ class: 'part-FilterBar', role: 'group', 'aria-label': text.filters }).children(
                    conditions.length > 1 ? InputSelect(h, { key: 'match', label: text.match, labelHidden: true, size: 's', value: match, options: { all: text.all, any: text.any }, onUpdate: (next) => Message.Queried({ query: query.with({ match: next }) }) }) : undefined,
                    conditions.map((condition, index) => {
                        const label = byName.get(condition.field)?.describeRule(condition, text, format, timeZone) ?? condition.field;
                        const isPaused = condition.paused === true;
                        const { paused: _, ...active } = condition;
                        return Part(h.span.key(`${index}`).attrs({ role: 'group', 'aria-label': label, 'data-paused': isPaused ? '' : undefined }), 'group', { axis: 'inline' }).children(
                            popover.trigger({ element: Part(h.button.attr('id', triggerId(index)), 'button', { size: 's' }) }).children(label, isPaused ? h.span.attr('data-visually-hidden', '').children(`, ${text.paused}`) : undefined),
                            Button(h, { element: Part(h.button.attrs({ class: 'part-FilterBar-pause', 'aria-label': text.pause({ label }), 'aria-pressed': `${isPaused}` }), 'button', { size: 's', shape: 'square' }), onPress: replace(index, isPaused ? active : { ...condition, paused: true }) }),
                            Button(h, { element: Part(h.button.attrs({ class: 'part-FilterBar-remove', 'aria-label': text.remove({ label }) }), 'button', { size: 's', shape: 'square' }), onPress: replace(index) }),
                        );
                    }),
                    popover.trigger({ element: Part(h.button.key('new').attr('id', triggerId(null)), 'button', { size: 's', variant: 'ghost' }) }).children(text.add),
                    popover
                        .portal(h.div)
                        ?.children(
                            popover
                                .positioner(h.div)
                                .children(popover.popup(h.div).children(popover.title(h.h3.attr('data-visually-hidden', '')).children(text.condition), draft === null ? undefined : h.form.class('part-FilterBar-form').on('submit', Message.Submitted(), { preventDefault: true }).children(drawEditor(draft)))),
                        ),
                ),
        });
    },
});

const CollectionFilterBar = Html.component({ name: 'CollectionFilterBar', props: Props, model: Schema.Null, message: QueryKey.Message }).make({ init: () => null, update: ($, message) => $.send(QueryKey, message), view: (h) => Bar(h, { props: h.props, onEmit: Function.identity }) });

type Options = typeof Props.Type & { readonly key?: string | undefined };

function FilterBar<Msg>(h: Localized<Msg>, options: Options & { readonly onQuery: (query: CollectionQuery) => Msg }): ReturnType<typeof Bar<Msg>>;
function FilterBar<Msg>(h: Localized<Msg>, options: Options): ReturnType<typeof CollectionFilterBar<Msg>>;
function FilterBar<Msg>(h: Localized<Msg>, { key, onQuery, ...props }: Options & { readonly onQuery?: (query: CollectionQuery) => Msg }) {
    const options = { ...(key !== undefined && { key }), props };
    return onQuery === undefined ? CollectionFilterBar(h, options) : Bar(h, { ...options, onEmit: { Queried: ({ query }) => onQuery(query) } });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FilterBar };
