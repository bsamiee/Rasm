import type { RecordFields } from '@rasm/records/fields';
import { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { Array, DateTime, Match, Option, Predicate, Record, Redacted, Schema } from 'effect';
import type { View } from 'effect/ui';
import { decorate } from '#/decorate';
import { InputCheckbox } from '#/input/checkbox';
import { InputChoice } from '#/input/choice';
import { InputDate } from '#/input/date';
import { InputField } from '#/input/field';
import { InputFile } from '#/input/file';
import { InputNumber } from '#/input/number';
import { schemaOptions } from '#/input/schema-options';
import { InputSelect } from '#/input/select';
import { InputText } from '#/input/text';
import type { Localized } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

type Description = RecordFields<Record.ReadonlyRecord<string, unknown>>[string];

interface RowAction<Msg> {
    readonly id: string;
    readonly label: string;
    readonly message: Msg;
}

interface SchemaInput<Msg> extends InputField<unknown, Msg> {
    readonly definition: Description;
    readonly precision?: 'day' | 'minute' | 'second' | undefined;
    readonly timeZone?: DateTime.TimeZone | undefined;
    readonly options?: readonly { readonly value: unknown; readonly label: string }[] | undefined;
    readonly fields?: Record.ReadonlyRecord<string, SchemaInput<Msg>> | undefined;
    readonly tag?: (InputField<unknown, Msg> & { readonly options: readonly { readonly value: string; readonly label: string }[] }) | undefined;
    readonly cases?: Record.ReadonlyRecord<string, SchemaInput<Msg> | undefined> | undefined;
    readonly rows?: readonly { readonly key: string; readonly field: SchemaInput<Msg>; readonly remove?: RowAction<Msg> | undefined; readonly earlier?: RowAction<Msg> | undefined; readonly later?: RowAction<Msg> | undefined }[] | undefined;
    readonly add?: RowAction<Msg> | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const createParser = ({ text: codec }: Description) => {
    const decode = Schema.decodeUnknownOption(codec);
    const encode = (value: unknown) => Option.filter(Schema.encodeUnknownOption(codec)(value), Predicate.isString);
    return {
        format: (value: unknown): string => Option.getOrElse(encode(value), () => (Predicate.isString(value) ? value : '')),
        parse: (text: string): unknown => Option.getOrElse(decode(text), () => text),
        parseUnfinished: (text: string): unknown =>
            Option.getOrElse(
                Option.filter(decode(text), (value) => Option.contains(encode(value), text)),
                () => text,
            ),
        parseInstant: (instant: DateTime.DateTime, zone: DateTime.TimeZone): unknown =>
            decode(DateTime.formatIso(instant)).pipe(
                Option.orElse(() => instant.pipe(DateTime.setZone(zone), DateTime.formatIsoZoned, decode)),
                Option.getOrElse(() => instant),
            ),
    };
};

const toInstant = (value: unknown): Option.Option<DateTime.DateTime> => (DateTime.isDateTime(value) ? Option.some(value) : Option.filter(Option.some(value), Predicate.isDate).pipe(Option.flatMap(DateTime.make)));

const createScale = ({ minimum, maximum, step }: { readonly minimum: { readonly value: unknown } | undefined; readonly maximum: { readonly value: unknown } | undefined; readonly step: number | undefined }) =>
    NumericScale.makeOption({ ...(Predicate.isNumber(minimum?.value) && { minimum: minimum.value }), ...(Predicate.isNumber(maximum?.value) && { maximum: maximum.value }), ...(step === undefined ? { stride: 1 } : { step }) });

const drawAction = <Msg>(h: Localized<Msg>, action: RowAction<Msg> | undefined, rowLabel?: string) =>
    action === undefined
        ? undefined
        : decorate(h.button.key(action.id).attrs({ type: 'button', 'aria-label': rowLabel === undefined ? undefined : `${action.label}: ${rowLabel}` }), 'button', { size: 'xs' })
              .on('click', action.message)
              .children(action.label);

const drawGroup = <Msg>(h: Localized<Msg>, { value: _value, onUpdate: _onUpdate, onCommit: _onCommit, onClear: _onClear, ...field }: InputField<unknown, Msg>, content: readonly View.Input<Msg>[]) =>
    InputField(h, { ...field, labelElement: 'legend', filled: content.length > 0 }, (control) => decorate(control.group(h.div), 'stack').children(...content));

const SchemaInput = <Msg>(h: Localized<Msg>, field: SchemaInput<Msg>): View.Input<Msg> => {
    const { definition, precision = 'minute', timeZone, options = schemaOptions(definition) ?? [], fields = {}, tag, cases = {}, rows = [], add, value, onUpdate, onCommit, ...frame } = field;
    const parser = createParser(definition);
    const drawText = () => InputText(h, { ...frame, value: parser.format(value), onUpdate: onUpdate && ((text) => onUpdate(parser.parseUnfinished(text))), onCommit: onCommit && ((text) => onCommit(parser.parse(text))) });
    const drawFields = (entries: Record.ReadonlyRecord<string, SchemaInput<Msg>>) => Record.values(entries).map((entry) => SchemaInput(h, entry));
    const drawFiles = (files: readonly unknown[], multiple: boolean, toValue: (files: readonly File[]) => unknown) => {
        const commit = onCommit ?? onUpdate;
        return InputFile(h, {
            ...frame,
            multiple,
            value: files.filter((file) => file instanceof File).map((file, index) => ({ id: `${index}.${file.name}`, name: file.name, type: file.type, size: file.size, file })),
            onCommit: commit && ((items) => commit(toValue(items.flatMap(({ file }) => Array.fromNullishOr(file))))),
        });
    };
    return Match.value(definition.control).pipe(
        Match.withReturnType<View.Input<Msg>>(),
        Match.tag('Text', ({ secret }) =>
            secret ? InputText(h, { ...frame, type: 'password', autocomplete: 'off', value: Option.some(value).pipe(Option.filter(Redacted.isRedacted), Option.map(Redacted.value), Option.filter(Predicate.isString), Option.map(Redacted.make), Option.getOrNull), onUpdate, onCommit }) : drawText(),
        ),
        Match.tag('Number', ({ limits }) => InputNumber(h, { ...frame, value: Predicate.isNumber(value) ? value : null, scale: Option.getOrUndefined(createScale(limits)), onUpdate, onCommit })),
        Match.tag('Instant', ({ limits }) => {
            const current = Option.getOrNull(toInstant(value));
            const zone = timeZone ?? (current !== null && DateTime.isZoned(current) ? current.zone : DateTime.zoneMakeLocal());
            const convert = (send: typeof onCommit) => send && ((instant: DateTime.Utc) => send(parser.parseInstant(instant, zone)));
            return InputDate(h, { ...frame, timeZone: zone, precision, timeZone, value: current, minimum: Option.getOrUndefined(toInstant(limits.minimum?.value)), maximum: Option.getOrUndefined(toInstant(limits.maximum?.value)), onUpdate: convert(onUpdate), onCommit: convert(onCommit) });
        }),
        Match.tag('Flag', () => InputCheckbox(h, { ...frame, value: Predicate.isBoolean(value) ? value : null, onUpdate, onCommit })),
        Match.tag('File', () => drawFiles([value], false, ([file]) => file)),
        Match.tag('Choice', () => InputSelect(h, { ...frame, options: options.map((option, index) => ({ ...option, id: `${index}` })), value, onUpdate, onCommit })),
        Match.tag('Choices', () => InputChoice(h, { ...frame, options: options.map((option, index) => ({ ...option, id: `${index}` })), multiple: true, value: Predicate.isIterable(value) ? [...value] : [], onUpdate, onCommit })),
        Match.tag('Record', () => drawGroup(h, { ...field, required: false }, drawFields(fields))),
        Match.tag('Union', () =>
            h.div.key(field.key ?? field.label).children(
                tag === undefined ? undefined : InputSelect(h, { ...tag, value: Predicate.isString(tag.value) ? tag.value : null, options: tag.options }),
                Record.toEntries(cases).flatMap(([name, entry]) => (entry?.fields === undefined || Record.isEmptyReadonlyRecord(entry.fields) ? [] : [drawGroup(h, { ...entry, key: name, label: name, path: undefined, errors: [], required: false }, drawFields(entry.fields))])),
            ),
        ),
        Match.tag('List', ({ item }) =>
            item.control._tag === 'File'
                ? drawFiles(Array.isArray(value) ? value : [], true, (files) => files)
                : drawGroup(h, field, [...rows.map(({ key, field: row, remove, earlier, later }) => SchemaInput(h, { ...row, key, below: [drawAction(h, earlier, row.label), drawAction(h, later, row.label), drawAction(h, remove, row.label)] })), drawAction(h, add)]),
        ),
        Match.orElse(drawText),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaInput };
