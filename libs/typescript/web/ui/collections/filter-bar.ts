import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import type { RecordFields } from '@rasm/records/fields';
import { Array, DateTime, Equal, Function, Match, Option, Predicate, Record, Schema, SchemaGetter } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Popover } from 'effect/ui/kit';
import { CollectionQuery } from '#/collections/query';
import { QueryKey } from '#/collections/query-key';
import { decorate } from '#/decorate';
import { InputChoice } from '#/input/choice';
import { SchemaInput } from '#/input/schema-input';
import { schemaOptions } from '#/input/schema-options';
import { InputSelect } from '#/input/select';
import { type Localized, LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const FilterPopover = decorate(Popover, 'FilterBar');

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

type Fields = RecordFields<Record.ReadonlyRecord<string, unknown>>;

type Field = Fields[string];

type Condition = CollectionQuery['conditions'][number];

interface RowSchema {
    readonly fields: Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>;
}

const Operator = Schema.Literals(['is', 'isNot', 'range', 'isEmpty', 'isPresent']);

const Draft = Schema.Struct({ index: Schema.NullOr(Schema.Int), field: Schema.String, operator: Operator, values: Schema.Array(Schema.Unknown), minimum: Schema.Unknown, maximum: Schema.Unknown });

const Message = UiSchema.TaggedEnum({ OpenedEditor: { index: Schema.NullOr(Schema.Int) }, ClosedEditor: {}, ChangedDraft: { draft: Draft }, Submitted: {}, Queried: { query: CollectionQuery } });

const isValues = Schema.is(Schema.NonEmptyArray(Schema.Json));

const operators: Record.ReadonlyRecord<string, readonly (typeof Operator.Type)[]> = { Choice: ['is', 'isNot'], Flag: ['is'], Instant: ['range'], Number: ['range', 'is', 'isNot'], Text: ['is', 'isNot'] };

const parentValue = <A>(isValue: (value: unknown) => value is A) => Schema.declare(isValue).pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'fields come from the parent'), encode: SchemaGetter.succeed(null) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const createCodecs = Function.memoize((schema: RowSchema) => Record.map(schema.fields, (field) => Schema.toCodecJson(field)));

const listOperators = ({ control, required }: Field): readonly (typeof Operator.Type)[] => [...(operators[control._tag] ?? []), ...(required ? [] : (['isEmpty', 'isPresent'] as const))];

const readOperator = (rule: Condition['rule']): typeof Operator.Type => {
    const values = isValues(rule) ? rule : rule.not;
    const [present, absent] = isValues(rule) ? (['is', 'isEmpty'] as const) : (['isNot', 'isPresent'] as const);
    const comparison = values?.every(Predicate.isNull) === true ? absent : present;
    return values === undefined ? 'range' : comparison;
};

const toInstant = (value: unknown): Option.Option<DateTime.DateTime> => (DateTime.isDateTime(value) ? Option.some(value) : Option.flatMap(Option.liftPredicate(value, Predicate.isDate), DateTime.make));

const toEndOfDay = (value: unknown, zone: DateTime.TimeZone): unknown => {
    const endInZone = (instant: DateTime.DateTime) => DateTime.endOf(DateTime.setZone(instant, zone), 'day');
    return Match.value(value).pipe(
        Match.when(DateTime.isDateTime, (instant) => (DateTime.isZoned(instant) ? endInZone(instant) : DateTime.toUtc(endInZone(instant)))),
        Match.when(Predicate.isDate, (date) => DateTime.toDateUtc(endInZone(DateTime.makeUnsafe(date)))),
        Match.orElse(Function.identity),
    );
};

class ConditionField {
    readonly definition: Field;

    readonly #codec: Schema.Codec<unknown, Schema.Json>;

    constructor(definition: Field, codec: Schema.Codec<unknown, Schema.Json>) {
        this.definition = definition;
        this.#codec = codec;
    }

    listOptions(text: ReturnType<typeof texts>): readonly { readonly value: unknown; readonly label: string }[] {
        const answers = [
            { value: true, label: text.yes },
            { value: false, label: text.no },
        ];
        return this.definition.control._tag === 'Flag' ? answers : (schemaOptions(this.definition) ?? []);
    }

    createDraft(index: number | null, rule?: Condition['rule']): typeof Draft.Type {
        const decode = (json: Schema.Json | undefined): unknown => Option.getOrNull(Option.flatMap(Option.fromNullishOr(json), Schema.decodeOption(this.#codec)));
        const bounds = rule === undefined || isValues(rule) ? {} : rule;
        const values = rule !== undefined && isValues(rule) ? rule : (bounds.not ?? []);
        return { index, field: this.definition.name, operator: rule === undefined ? (listOperators(this.definition)[0] ?? 'is') : readOperator(rule), values: values.map(decode).filter(Predicate.isNotNull), minimum: decode(bounds.gte ?? bounds.gt), maximum: decode(bounds.lte ?? bounds.lt) };
    }

    createRule({ operator, values, minimum, maximum }: typeof Draft.Type, zone: DateTime.TimeZone): Option.Option<Condition['rule']> {
        const encode = (value: unknown) =>
            Option.flatMap(
                Option.liftPredicate(value, (entered) => entered !== null && entered !== ''),
                Schema.encodeUnknownOption(this.#codec),
            );
        const included = Array.getSomes(values.map(encode));
        const range = Record.getSomes({ gte: encode(minimum), lte: encode(toEndOfDay(maximum, zone)) });
        return Schema.decodeUnknownOption(CollectionQuery.fields.conditions.value.fields.rule)({ is: included, isNot: { not: included }, range, isEmpty: [null], isPresent: { not: [null] } }[operator]);
    }

    describe({ rule }: Condition, text: ReturnType<typeof texts>, format: Format, zone: DateTime.TimeZone): string {
        const { title } = this.definition;
        const { operator, minimum, maximum, ...draft } = this.createDraft(null, rule);
        const options = this.listOptions(text);
        const formatValue = (value: unknown): string =>
            options.find((option) => Equal.equals(option.value, value))?.label ??
            Option.match(toInstant(value), {
                onSome: (instant) => format.date(instant, { dateStyle: 'medium', timeZone: DateTime.zoneToString(zone) }),
                onNone: () => (Predicate.isNumber(value) ? format.number(value) : Option.getOrElse(Option.filter(Schema.encodeUnknownOption(this.definition.text)(value), Predicate.isString), () => '')),
            });
        const values = draft.values.map(formatValue);
        const bound = minimum === null ? text.atMost({ label: title, maximum: formatValue(maximum) }) : text.atLeast({ label: title, minimum: formatValue(minimum) });
        return {
            is: () => text.includes({ label: title, values }),
            isNot: () => text.excludes({ label: title, values }),
            range: () => (minimum === null || maximum === null ? bound : text.between({ label: title, minimum: formatValue(minimum), maximum: formatValue(maximum) })),
            isEmpty: () => text.empty({ label: title }),
            isPresent: () => text.present({ label: title }),
        }[operator]();
    }
}

const describeField = (schema: RowSchema, fields: Fields, name: string): ConditionField | undefined => {
    const field = fields[name];
    const codec = createCodecs(schema)[name];
    return field === undefined || codec === undefined ? undefined : new ConditionField(field, codec);
};

const listFilterable = (fields: Fields): readonly Field[] => Record.values(fields).filter(({ control }) => operators[control._tag] !== undefined && !(control._tag === 'Text' && control.secret));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Events = UiSchema.TaggedEnum({ Queried: { query: CollectionQuery } });

const Props = Schema.Struct({ schema: parentValue((value): value is RowSchema => Predicate.hasProperty(value, 'fields')), fields: parentValue((value): value is Fields => Predicate.isObject(value)), query: CollectionQuery, timeZone: Schema.optionalKey(Schema.TimeZone) });

const Bar = Html.component({ name: 'FilterBar', props: Props, model: Schema.Struct({ draft: Schema.NullOr(Draft), isOpen: Schema.Boolean }), message: Message, events: Events, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => ({ draft: null, isOpen: false }),
    update: ($, message) => {
        const { schema, fields, query, timeZone = DateTime.zoneMakeLocal() } = $.props;
        const { draft } = $.model;
        const publish = (next: CollectionQuery) => $.evolve({ isOpen: false }).emit(Events.Queried({ query: next }));
        return Message.match(message, {
            OpenedEditor: ({ index }) => {
                const condition = index === null ? undefined : query.conditions[index];
                const field = describeField(schema, fields, condition?.field ?? listFilterable(fields)[0]?.name ?? '');
                return field === undefined ? $.model : $.set({ draft: field.createDraft(index, condition?.rule), isOpen: true });
            },
            ClosedEditor: () => $.evolve({ isOpen: false }),
            ChangedDraft: ({ draft: next }) => $.evolve({ draft: next }),
            Submitted: () =>
                Option.fromNullishOr(draft).pipe(
                    Option.flatMap((submitted) => Option.map(describeField(schema, fields, submitted.field)?.createRule(submitted, timeZone) ?? Option.none(), (rule) => ({ index: submitted.index ?? query.conditions.length, field: submitted.field, rule }))),
                    Option.match({ onNone: () => $.model, onSome: ({ index, field, rule }) => publish(query.with({ conditions: query.conditions.toSpliced(index, 1, { ...query.conditions[index], field, rule }) })) }),
                ),
            Queried: ({ query: next }) => publish(next),
        });
    },
    view: (h, { draft, isOpen }) => {
        const { schema, fields, query, timeZone = DateTime.zoneMakeLocal() } = h.props;
        const text = texts(h.reads.locale);
        const format = Format.of(h.reads.locale ?? text.locale);
        const { conditions, match } = query;
        const replace = (index: number, ...next: readonly Condition[]) => Message.Queried({ query: query.with({ conditions: conditions.toSpliced(index, 1, ...next) }) });
        const triggerId = (index: number | null) => h.id('trigger', `${index ?? 'new'}`);
        const drawEditor = (current: typeof Draft.Type) => {
            const field = describeField(schema, fields, current.field);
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
                condition === undefined
                    ? InputSelect(h, { key: 'field', label: text.field, size: 's', value: current.field, options: listFilterable(fields).map(({ name, title }) => ({ value: name, label: title })), onUpdate: (name) => Message.ChangedDraft({ draft: describeField(schema, fields, name)?.createDraft(null) ?? current }) })
                    : undefined,
                InputSelect(h, { key: 'operator', label: text.condition, size: 's', value: current.operator, options: (field === undefined ? [] : listOperators(field.definition)).map((operator) => ({ value: operator, label: text[operator] })), onUpdate: (operator) => change({ operator }) }),
                ...editors[current.operator](),
                decorate(h.div.key('actions'), 'stack', { axis: 'inline', gap: '2xs' }).children(
                    decorate(h.button.attr('type', 'submit'), 'button', { size: 's', variant: 'solid', tone: 'accent' }).children(text.apply),
                    condition === undefined || match === 'all' ? undefined : Button(h, { element: decorate(h.button, 'button', { size: 's' }), onPress: replace(current.index ?? 0, condition, condition) }).children(text.duplicate),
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
                        const label = describeField(schema, fields, condition.field)?.describe(condition, text, format, timeZone) ?? condition.field;
                        const isPaused = condition.paused === true;
                        const { paused: _, ...active } = condition;
                        return decorate(h.span.key(`${index}`).attrs({ role: 'group', 'aria-label': label, 'data-paused': isPaused ? '' : undefined }), 'group', { axis: 'inline' }).children(
                            popover.trigger({ element: decorate(h.button.attr('id', triggerId(index)), 'button', { size: 's' }) }).children(label, isPaused ? h.span.attr('data-visually-hidden', '').children(`, ${text.paused}`) : undefined),
                            Button(h, { element: decorate(h.button.attrs({ class: 'part-FilterBar-pause', 'aria-label': text.pause({ label }), 'aria-pressed': `${isPaused}` }), 'button', { size: 's', shape: 'square' }), onPress: replace(index, isPaused ? active : { ...condition, paused: true }) }),
                            Button(h, { element: decorate(h.button.attrs({ class: 'part-FilterBar-remove', 'aria-label': text.remove({ label }) }), 'button', { size: 's', shape: 'square' }), onPress: replace(index) }),
                        );
                    }),
                    popover.trigger({ element: decorate(h.button.key('new').attr('id', triggerId(null)), 'button', { size: 's', variant: 'ghost' }) }).children(text.add),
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

const CollectionFilterBar = Html.component({ name: 'CollectionFilterBar', props: Props, model: Schema.Null, message: Events }).make({ init: () => null, update: { Queried: ($, { query }) => $.send(QueryKey, QueryKey.Queried({ query })) }, view: (h) => Bar(h, { props: h.props, onEmit: { Queried: Events.Queried } }) });

interface Options {
    readonly key?: string | undefined;
    readonly schema: RowSchema;
    readonly fields: Fields;
    readonly query: CollectionQuery;
    readonly timeZone?: DateTime.TimeZone;
}

function FilterBar<Msg>(h: Localized<Msg>, options: Options & { readonly onQuery: (query: CollectionQuery) => Msg }): ReturnType<typeof Bar<Msg>>;
function FilterBar<Msg>(h: Localized<Msg>, options: Options): ReturnType<typeof CollectionFilterBar<Msg>>;
function FilterBar<Msg>(h: Localized<Msg>, { key, onQuery, ...props }: Options & { readonly onQuery?: (query: CollectionQuery) => Msg }): unknown {
    const identity = key === undefined ? {} : { key };
    return onQuery === undefined ? CollectionFilterBar(h, { ...identity, props }) : Bar(h, { ...identity, props, onEmit: { Queried: ({ query }) => onQuery(query) } });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FilterBar };
