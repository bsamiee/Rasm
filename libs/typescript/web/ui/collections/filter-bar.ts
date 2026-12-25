import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import type { RecordFields } from '@rasm/records/fields';
import { Array, DateTime, Function, Match, Option, Predicate, Record, Schema, SchemaGetter } from 'effect';
import { UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Popover } from 'effect/ui/kit';
import { CollectionQuery } from '#/collections/query';
import { QueryKey } from '#/collections/query-key';
import { decorate } from '#/decorate';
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

const Draft = Schema.Struct({ index: Schema.NullOr(Schema.Int), field: Schema.String, operator: Operator, values: Schema.Array(Schema.String), minimum: Schema.String, maximum: Schema.String });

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

const inputTypes: Record.ReadonlyRecord<string, 'date' | 'number'> = { Instant: 'date', Number: 'number' };

class ConditionText {
    readonly #field: Field;

    readonly #codec: Schema.Codec<unknown, Schema.Json>;

    constructor(field: Field, codec: Schema.Codec<unknown, Schema.Json>) {
        this.#field = field;
        this.#codec = codec;
    }

    encode(json: Schema.Json | undefined): string {
        const text = Option.fromUndefinedOr(json).pipe(
            Option.flatMap(Schema.decodeOption(this.#codec)),
            Option.flatMap(Schema.encodeUnknownOption(this.#field.text)),
            Option.filter(Predicate.isString),
            Option.getOrElse(() => ''),
        );
        return this.#field.control._tag === 'Instant' ? text.slice(0, 10) : text;
    }

    decode(text: string, time = ''): Option.Option<Schema.Json> {
        return Option.liftPredicate(text, (value) => value.trim() !== '').pipe(
            Option.flatMap((value) => Schema.decodeOption(this.#field.text)(`${value}${this.#field.control._tag === 'Instant' ? time : ''}`)),
            Option.flatMap(Schema.encodeUnknownOption(this.#codec)),
        );
    }

    createDraft(index: number | null, rule: Condition['rule'] | undefined): typeof Draft.Type {
        const bounds = rule === undefined || isValues(rule) ? {} : rule;
        const values = rule !== undefined && isValues(rule) ? rule : (bounds.not ?? []);
        return { index, field: this.#field.name, operator: rule === undefined ? (listOperators(this.#field)[0] ?? 'is') : readOperator(rule), values: values.filter(Predicate.isNotNull).map((value) => this.encode(value)), minimum: this.encode(bounds.gte ?? bounds.gt), maximum: this.encode(bounds.lte ?? bounds.lt) };
    }

    createRule({ operator, values, minimum, maximum }: typeof Draft.Type): Option.Option<Condition['rule']> {
        const decodeRule = Schema.decodeUnknownOption(CollectionQuery.fields.conditions.value.fields.rule);
        const included = Array.getSomes(values.map((value) => this.decode(value)));
        const range = Record.getSomes({ gte: this.decode(minimum, 'T00:00:00.000Z'), lte: this.decode(maximum, 'T23:59:59.999Z') });
        return decodeRule({ is: included, isNot: { not: included }, range, isEmpty: [null], isPresent: { not: [null] } }[operator]);
    }

    describe({ rule }: Condition, text: ReturnType<typeof texts>, format: Format): string {
        const { title, control } = this.#field;
        const { operator, values, minimum, maximum } = this.createDraft(null, rule);
        const formatValue = (value: string): string =>
            Match.value(control).pipe(
                Match.tag('Choice', ({ options }) => options.find((option) => option.value === value)?.title ?? value),
                Match.tag('Flag', () => (value === 'true' ? text.yes : text.no)),
                Match.tag('Number', () => format.number(Number(value))),
                Match.tag('Instant', () => format.date(DateTime.makeUnsafe(value), { dateStyle: 'medium', timeZone: 'UTC' })),
                Match.orElse(() => value),
            );
        const names = values.map(formatValue);
        const rangeTypes = minimum === '' ? text.atMost({ label: title, maximum: maximum === '' ? '' : formatValue(maximum) }) : text.atLeast({ label: title, minimum: formatValue(minimum) });
        return {
            is: () => text.includes({ label: title, values: names }),
            isNot: () => text.excludes({ label: title, values: names }),
            range: () => (minimum !== '' && maximum !== '' ? text.between({ label: title, minimum: formatValue(minimum), maximum: formatValue(maximum) }) : rangeTypes),
            isEmpty: () => text.empty({ label: title }),
            isPresent: () => text.present({ label: title }),
        }[operator]();
    }
}

const createText = (schema: RowSchema, fields: Fields, name: string): ConditionText | undefined => {
    const field = fields[name];
    const codec = createCodecs(schema)[name];
    return field === undefined || codec === undefined ? undefined : new ConditionText(field, codec);
};

const listFilterable = (fields: Fields): readonly Field[] => Record.values(fields).filter(({ control }) => operators[control._tag] !== undefined && !(control._tag === 'Text' && control.secret));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Events = UiSchema.TaggedEnum({ Queried: { query: CollectionQuery } });

const Props = Schema.Struct({ schema: parentValue((value): value is RowSchema => Predicate.hasProperty(value, 'fields')), fields: parentValue((value): value is Fields => Predicate.isObject(value)), query: CollectionQuery });

const Bar = Html.component({ name: 'FilterBar', props: Props, model: Schema.Struct({ draft: Schema.NullOr(Draft), isOpen: Schema.Boolean }), message: Message, events: Events, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => ({ draft: null, isOpen: false }),
    update: ($, message) => {
        const { schema, fields, query } = $.props;
        const { draft } = $.model;
        const publish = (next: CollectionQuery) => $.evolve({ isOpen: false }).emit(Events.Queried({ query: next }));
        return Message.match(message, {
            OpenedEditor: ({ index }) => {
                const condition = index === null ? undefined : query.conditions[index];
                const text = createText(schema, fields, condition?.field ?? listFilterable(fields)[0]?.name ?? '');
                return text === undefined ? $.model : $.set({ draft: text.createDraft(index, condition?.rule), isOpen: true });
            },
            ClosedEditor: () => $.evolve({ isOpen: false }),
            ChangedDraft: ({ draft: next }) => $.evolve({ draft: next }),
            Submitted: () =>
                Option.fromNullishOr(draft).pipe(
                    Option.flatMap((submitted) => Option.map(createText(schema, fields, submitted.field)?.createRule(submitted) ?? Option.none(), (rule) => ({ index: submitted.index ?? query.conditions.length, field: submitted.field, rule }))),
                    Option.match({ onNone: () => $.model, onSome: ({ index, field, rule }) => publish(query.with({ conditions: query.conditions.toSpliced(index, 1, { ...query.conditions[index], field, rule }) })) }),
                ),
            Queried: ({ query: next }) => publish(next),
        });
    },
    view: (h, { draft, isOpen }) => {
        const { schema, fields, query } = h.props;
        const text = texts(h.reads.locale);
        const format = Format.of(h.reads.locale ?? text.locale);
        const { conditions, match } = query;
        const replace = (index: number, ...next: readonly Condition[]) => Message.Queried({ query: query.with({ conditions: conditions.toSpliced(index, 1, ...next) }) });
        const triggerId = (index: number | null) => h.id('trigger', `${index ?? 'new'}`);
        const drawField = (key: string, label: string, control: (id: string) => View.Input<typeof Message.Type>) =>
            h.div
                .key(key)
                .attr('part', 'FilterBar-field')
                .children(decorate(h.label.attr('for', h.id('field', key)), 'label').children(label), decorate(h.span, 'inputGroup', { size: 's' }).children(control(h.id('field', key))));
        const drawSelect = (key: string, label: string, value: string, options: readonly { readonly value: string; readonly title: string }[], onUpdate: (value: string) => typeof Message.Type) =>
            drawField(key, label, (id) =>
                h.select
                    .attr('id', id)
                    .value(value)
                    .on('change', ({ value: selected }) => onUpdate(selected))
                    .children(options.map((option) => h.option.key(option.value).attr('value', option.value).children(option.title))),
            );
        const drawEditor = (current: typeof Draft.Type) => {
            const field = fields[current.field];
            const control = field?.control;
            const change = (changes: Partial<typeof Draft.Type>) => Message.ChangedDraft({ draft: { ...current, ...changes } });
            const inputType = inputTypes[control?._tag ?? ''] ?? 'text';
            const drawInput = (key: 'value' | 'minimum' | 'maximum', label: string, value: string) =>
                drawField(key, label, (id) =>
                    h.input
                        .attrs({ id, type: inputType, step: inputType === 'number' ? 'any' : undefined })
                        .value(value)
                        .on('input', ({ value: input }) => change(key === 'value' ? { values: [input] } : { [key]: input })),
                );
            const options = [
                ...(control?._tag === 'Choice' ? control.options : []),
                ...(control?._tag === 'Flag'
                    ? [
                          { value: 'true', title: text.yes },
                          { value: 'false', title: text.no },
                      ]
                    : []),
            ];
            const drawOptions = () =>
                h.fieldset
                    .key('options')
                    .attrs({ part: 'FilterBar-options', 'aria-label': text.value })
                    .children(
                        options.map(({ value, title }) =>
                            h.label.key(value).children(
                                h.input
                                    .attr('type', 'checkbox')
                                    .checked(current.values.includes(value))
                                    .on('change', ({ checked }) => change({ values: checked ? [...current.values, value] : current.values.filter((entry) => entry !== value) })),
                                title,
                            ),
                        ),
                    );
            const drawValue = () => (options.length > 0 ? drawOptions() : drawInput('value', text.value, current.values[0] ?? ''));
            const editors = { range: () => [drawInput('minimum', text.from, current.minimum), drawInput('maximum', text.to, current.maximum)], is: () => [drawValue()], isNot: () => [drawValue()], isEmpty: () => [], isPresent: () => [] };
            const condition = current.index === null ? undefined : conditions[current.index];
            return [
                condition === undefined
                    ? drawSelect(
                          'field',
                          text.field,
                          current.field,
                          listFilterable(fields).map(({ name, title }) => ({ value: name, title })),
                          (name) => Message.ChangedDraft({ draft: createText(schema, fields, name)?.createDraft(null, undefined) ?? current }),
                      )
                    : undefined,
                drawSelect(
                    'operator',
                    text.condition,
                    current.operator,
                    (field === undefined ? [] : listOperators(field)).map((operator) => ({ value: operator, title: text[operator] })),
                    (operator) => change({ operator: Schema.is(Operator)(operator) ? operator : current.operator }),
                ),
                editors[current.operator](),
                decorate(h.div.key('actions'), 'stack', { axis: 'inline', gap: '2xs' }).children(
                    decorate(h.button.attr('type', 'submit'), 'button', { size: 's', variant: 'solid', tone: 'accent' }).children(text.apply),
                    condition === undefined || match === 'all' ? undefined : Button(h, { element: decorate(h.button, 'button', { size: 's' }), onPress: replace(current.index ?? 0, condition, condition) }).children(text.duplicate),
                ),
            ].flat();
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
                h.div.attrs({ part: 'FilterBar', role: 'group', 'aria-label': text.filters }).children(
                    conditions.length > 1
                        ? decorate(h.span.key('match'), 'inputGroup', { size: 's' }).children(
                              h.select
                                  .attr('aria-label', text.match)
                                  .value(match)
                                  .on('change', ({ value }) => Message.Queried({ query: query.with({ match: value === 'any' ? 'any' : 'all' }) }))
                                  .children(h.option.key('all').attr('value', 'all').children(text.all), h.option.key('any').attr('value', 'any').children(text.any)),
                          )
                        : undefined,
                    conditions.map((condition, index) => {
                        const label = createText(schema, fields, condition.field)?.describe(condition, text, format) ?? condition.field;
                        const isPaused = condition.paused === true;
                        const { paused: _, ...active } = condition;
                        return decorate(h.span.key(`${index}`).attrs({ role: 'group', 'aria-label': label, 'data-paused': isPaused ? '' : undefined }), 'group', { joined: 'inline' }).children(
                            popover.trigger({ element: decorate(h.button.attr('id', triggerId(index)), 'button', { size: 's' }) }).children(label, isPaused ? h.span.attr('data-visually-hidden', '').children(`, ${text.paused}`) : undefined),
                            Button(h, { element: decorate(h.button.attrs({ part: 'FilterBar-pause', 'aria-label': text.pause({ label }), 'aria-pressed': `${isPaused}` }), 'button', { size: 's', shape: 'square' }), onPress: replace(index, isPaused ? active : { ...condition, paused: true }) }),
                            Button(h, { element: decorate(h.button.attrs({ part: 'FilterBar-remove', 'aria-label': text.remove({ label }) }), 'button', { size: 's', shape: 'square' }), onPress: replace(index) }),
                        );
                    }),
                    popover.trigger({ element: decorate(h.button.key('new').attr('id', triggerId(null)), 'button', { size: 's', variant: 'ghost' }) }).children(text.add),
                    popover
                        .portal(h.div)
                        ?.children(
                            popover
                                .positioner(h.div)
                                .children(popover.popup(h.div).children(popover.title(h.h3.attr('data-visually-hidden', '')).children(text.condition), draft === null ? undefined : h.form.attr('part', 'FilterBar-form').on('submit', Message.Submitted(), { preventDefault: true }).children(drawEditor(draft)))),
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
}

function FilterBar<Msg>(h: Localized<Msg>, options: Options & { readonly onQuery: (query: CollectionQuery) => Msg }): ReturnType<typeof Bar<Msg>>;
function FilterBar<Msg>(h: Localized<Msg>, options: Options): ReturnType<typeof CollectionFilterBar<Msg>>;
function FilterBar<Msg>(h: Localized<Msg>, { key, onQuery, ...props }: Options & { readonly onQuery?: (query: CollectionQuery) => Msg }): unknown {
    const identity = key === undefined ? {} : { key };
    return onQuery === undefined ? CollectionFilterBar(h, { ...identity, props }) : Bar(h, { ...identity, props, onEmit: { Queried: ({ query }) => onQuery(query) } });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FilterBar };
