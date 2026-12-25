import { LocaleKey } from '@rasm/intl/locale-key';
import { translate } from '@rasm/intl/translate';
import { RecordFields } from '@rasm/records/fields';
import { Array, Equal, Function, HashMap, HashSet, Match, Optic, Option, Predicate, Record, Result, Schema, SchemaIssue, SchemaTransformation, type StandardSchema, Stream, Struct } from 'effect';
import type { AtomRegistry } from 'effect/reactivity';
import { Command, Subscription, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import type { ListItem } from '#/display/list-item';
import { InputField } from '#/input/field';
import { UnsavedChangesGuard } from '#/input/unsaved-changes-guard';
import type { Localized } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

const Path = Schema.Array(Schema.Union([Schema.String, Schema.Natural]));

type Path = typeof Path.Type;

const Issues = Schema.Array(Schema.Struct({ path: Path, message: Schema.String }));

const Values = Schema.Record(Schema.String, Schema.Unknown);

const Draft = Schema.Struct({ value: Values, rowIds: Schema.HashMap(Path, Schema.Array(Schema.Natural)), nextRowId: Schema.Natural, edited: Schema.HashSet(Path), revealed: Schema.HashSet(Path), issues: Issues, isSubmitted: Schema.Boolean });

type Draft = typeof Draft.Type;

const Edit = UiSchema.TaggedEnum({
    Updated: { path: Path, value: Schema.Unknown },
    Committed: { path: Path, value: Schema.Unknown, replaced: Schema.optional(Path) },
    Blurred: { path: Path },
    Inserted: { path: Path, value: Schema.Unknown, before: Schema.optional(Schema.Natural) },
    Removed: { path: Path, index: Schema.Natural },
    Moved: { path: Path, index: Schema.Natural, by: Schema.Literals([-1, 1]) },
});

type Edit = typeof Edit.Type;

interface FormAction<Msg> extends ListItem<Msg> {
    readonly id: string;
    readonly message: Msg;
}

type FormFields<Fields, Msg> = { readonly [Name in keyof Fields & string]: Fields[Name] extends Schema.Top ? FormField<Fields[Name], Msg> : never };

type Opened<S, Msg> = S extends { readonly literals: readonly (infer Value)[] }
    ? { readonly options: readonly { readonly value: Value; readonly label: string }[] }
    : S extends { readonly cases: infer Cases extends Readonly<Record<string, Schema.Top>> }
      ? { readonly tag: DraftField<keyof Cases & string, Msg> & { readonly options: readonly { readonly value: keyof Cases & string; readonly label: string }[] }; readonly cases: { readonly [Name in keyof Cases]?: FormField<Cases[Name], Msg> } }
      : S extends { readonly fields: infer Fields }
        ? { readonly fields: FormFields<Fields, Msg> }
        : S extends Schema.$Array<infer Item extends Schema.Top> | Schema.NonEmptyArray<infer Item extends Schema.Top>
          ? Item extends { readonly literals: readonly (infer Value)[] }
              ? { readonly options: readonly { readonly value: Value; readonly label: string }[] }
              : {
                    readonly rows: readonly { readonly key: string; readonly field: FormField<Item, Msg>; readonly remove?: FormAction<Msg> | undefined; readonly earlier?: FormAction<Msg> | undefined; readonly later?: FormAction<Msg> | undefined }[];
                    readonly add?: FormAction<Msg> | undefined;
                    readonly insert: (value: Partial<Item['Type']>, before?: number) => Msg;
                }
          : S extends { readonly schema: infer Inner extends Schema.Top }
            ? Opened<Inner, Msg>
            : unknown;

interface DraftField<Value, Msg> extends Omit<InputField<Value, Msg>, 'onUpdate' | 'onCommit'> {
    readonly key: string;
    readonly definition: RecordFields[string];
    readonly onUpdate: (value: unknown) => Msg;
    readonly onCommit: (value: unknown) => Msg;
}

type FormField<S extends Schema.Top, Msg> = DraftField<NonNullable<S['Type']>, Msg> & Opened<S, Msg>;

interface Form<Fields extends Schema.Struct.Fields, Msg> {
    readonly fields: FormFields<Fields, Msg>;
    readonly status: typeof UnsavedChangesGuard.Status.Type;
    readonly isEdited: boolean;
    readonly issues: readonly { readonly path: Path; readonly label: string | undefined; readonly message: string }[];
    readonly focus: (path: readonly PropertyKey[]) => Msg;
    readonly submit: FormAction<Msg>;
    readonly reset: FormAction<Msg>;
    readonly step: { readonly index: number; readonly count: number; readonly title: string; readonly fields: readonly DraftField<unknown, Msg>[]; readonly back?: FormAction<Msg> | undefined; readonly next: FormAction<Msg>; readonly skip?: FormAction<Msg> | undefined };
}

interface Options {
    readonly mode?: 'change' | 'blur' | 'submit' | 'edited';
    readonly warnings?: ((value: Record.ReadonlyRecord<string, unknown>) => typeof Issues.Type) | undefined;
    readonly steps?: 'each' | readonly { readonly title: string; readonly fields: readonly string[]; readonly optional?: boolean }[] | undefined;
}

// --- [VALUES] --------------------------------------------------------------------------

const text = translate(
    'en',
    { required: 'Fill this in', save: 'Save', reset: 'Reset', add: 'Add', remove: 'Remove', earlier: 'Move up', later: 'Move down', back: 'Back', next: 'Next', skip: 'Skip', problem: 'This could not be saved' },
    {
        ar: { required: 'املأ هذا الحقل', save: 'حفظ', reset: 'إعادة ضبط', add: 'إضافة', remove: 'إزالة', earlier: 'نقل لأعلى', later: 'نقل لأسفل', back: 'رجوع', next: 'التالي', skip: 'تخطٍ', problem: 'تعذر الحفظ' },
        fa: { required: 'این را پر کنید', save: 'ذخیره', reset: 'بازنشانی', add: 'افزودن', remove: 'حذف', earlier: 'انتقال به بالا', later: 'انتقال به پایین', back: 'بازگشت', next: 'بعدی', skip: 'رد شدن', problem: 'ذخیره نشد' },
    },
);

const keepRevealed = ({ isRevealed }: { readonly isRevealed: boolean }) => isRevealed;

const revealRules: Record.ReadonlyRecord<NonNullable<Options['mode']>, Readonly<Record<'Updated' | 'Committed' | 'Blurred', (state: { readonly isEdited: boolean; readonly isRevealed: boolean }) => boolean>>> = {
    change: { Updated: Function.constTrue, Committed: Function.constTrue, Blurred: keepRevealed },
    blur: { Updated: keepRevealed, Committed: Function.constTrue, Blurred: Function.constTrue },
    submit: { Updated: Function.constFalse, Committed: Function.constFalse, Blurred: keepRevealed },
    edited: { Updated: Function.constFalse, Committed: Function.constTrue, Blurred: ({ isEdited, isRevealed }) => isEdited || isRevealed },
};

const FormRef = Html.ref('SchemaForm', 'form');

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAFT]

const toItems = (value: unknown): readonly unknown[] => (Array.isArray(value) ? value : []);

const toRecord = (value: unknown): Record.ReadonlyRecord<string, unknown> => (Predicate.isReadonlyObject(value) ? { ...value } : {});

const isSame = (a: unknown, b: unknown): boolean => (a instanceof Blob || b instanceof Blob ? a === b : Equal.equals(a, b));

const createDraft = (value: Record.ReadonlyRecord<string, unknown> = {}): Draft => ({ value, rowIds: HashMap.empty(), nextRowId: 0, edited: HashSet.empty(), revealed: HashSet.empty(), issues: [], isSubmitted: false });

const lensAt = (path: Path): Optic.Lens<unknown, unknown> =>
    path
        .map((segment) =>
            Predicate.isNumber(segment)
                ? Optic.makeLens<unknown, unknown>(
                      (parent) => toItems(parent)[segment],
                      (child, parent) => toItems(parent).with(segment, child),
                  )
                : Optic.makeLens<unknown, unknown>(
                      (parent) => toRecord(parent)[segment],
                      (child, parent) => Record.filter({ ...toRecord(parent), [segment]: child }, Predicate.isNotUndefined),
                  ),
        )
        .reduce<Optic.Lens<unknown, unknown>>((outer, inner) => outer.compose(inner), Optic.id<unknown>());

const identify = ({ rowIds }: Draft, path: Path): Path => path.reduce<Path>((id, segment) => Array.append(id, Predicate.isNumber(segment) ? (Option.getOrUndefined(HashMap.get(rowIds, id))?.[segment] ?? segment) : segment), []);

const locate = ({ rowIds }: Draft, id: Path): Option.Option<Path> => Option.all(id.map((segment, depth) => (Predicate.isNumber(segment) ? Option.match(HashMap.get(rowIds, id.slice(0, depth)), { onNone: () => Option.some(segment), onSome: Array.findFirstIndex((rowId) => rowId === segment) }) : Option.some(segment))));

const listIssues = (draft: Draft): typeof Issues.Type => draft.issues.flatMap(({ path: id, message }) => Option.toArray(Option.map(locate(draft, id), (path) => ({ path, message }))));

const dropIssues = (issues: typeof Issues.Type, ...ids: readonly Path[]) => issues.filter(({ path }) => !ids.some((id) => Equal.equals(id, path)));

const forget = (draft: Draft, id: Path): Draft => {
    const isOutside = (other: Path) => !Equal.equals(other.slice(0, id.length), id);
    return {
        ...draft,
        rowIds: HashMap.filter(draft.rowIds, (_, list) => isOutside(list)),
        edited: HashSet.filter(draft.edited, isOutside),
        revealed: HashSet.filter(draft.revealed, isOutside),
        issues: dropIssues(
            draft.issues.filter(({ path }) => isOutside(path)),
            [],
        ),
    };
};

const write = (draft: Draft, path: Path, value: unknown, replaced = path): Draft => ({ ...forget(draft, identify(draft, replaced)), value: toRecord(lensAt(path).replace(value, draft.value)) });

const arrangeRows = (draft: Draft, path: Path, arrange: <A>(rows: readonly A[], added: A) => readonly A[], value?: unknown): Draft => {
    const list = identify(draft, path);
    const lens = lensAt(path);
    const items = toItems(lens.get(draft.value));
    const rowIds = Option.getOrElse(HashMap.get(draft.rowIds, list), () => items.map((_, index) => index));
    const addedId = Math.max(draft.nextRowId, items.length);
    return { ...draft, value: toRecord(lens.replace(arrange(items, value), draft.value)), rowIds: HashMap.set(draft.rowIds, list, arrange(rowIds, addedId)), nextRowId: addedId + 1, issues: dropIssues(draft.issues, [], list) };
};

const applyEdit = (draft: Draft, edit: Edit, mode: NonNullable<Options['mode']>): Draft => {
    const id = identify(draft, edit.path);
    const state = { isEdited: HashSet.has(draft.edited, id), isRevealed: HashSet.has(draft.revealed, id) };
    const reveal = (next: Draft, event: 'Updated' | 'Committed' | 'Blurred'): Draft => ({ ...next, revealed: revealRules[mode][event](state) ? HashSet.add(next.revealed, id) : HashSet.remove(next.revealed, id) });
    const commit = (next: Draft): Draft => reveal({ ...next, edited: HashSet.add(next.edited, id) }, 'Committed');
    return Edit.match(edit, {
        Updated: ({ path, value }) => reveal({ ...write(draft, path, value), edited: HashSet.add(draft.edited, id) }, 'Updated'),
        Committed: ({ path, value, replaced }) => commit(write(draft, path, value, replaced)),
        Blurred: () => reveal(draft, 'Blurred'),
        Inserted: ({ path, value, before = Number.MAX_SAFE_INTEGER }) => commit(arrangeRows(draft, path, (rows, added) => rows.toSpliced(before, 0, added), value)),
        Removed: ({ path, index }) => commit(arrangeRows(forget(draft, identify(draft, [...path, index])), path, (rows) => rows.toSpliced(index, 1))),
        Moved: ({ path, index, by }) => commit(arrangeRows(draft, path, (rows) => rows.toSpliced(index, 1).toSpliced(index + by, 0, ...rows.slice(index, index + 1)))),
    });
};

const rowPathAfter = (draft: Draft, edit: Edit): Option.Option<Path> => {
    const lastIndex = (path: Path) => toItems(lensAt(path).get(draft.value)).length - 1;
    return Match.value(edit).pipe(
        Match.withReturnType<Option.Option<Path>>(),
        Match.tag('Removed', ({ path, index }) => Option.some(lastIndex(path) < 0 ? path : [...path, Math.min(index, lastIndex(path))])),
        Match.tag('Inserted', ({ path, before = Number.POSITIVE_INFINITY }) => Option.some([...path, Math.min(before, lastIndex(path))])),
        Match.orElse(() => Option.none()),
    );
};

const listServerChanges = (fields: RecordFields, local: unknown, base: unknown, server: unknown, parent: Path = []): readonly { readonly path: Path; readonly value: unknown }[] =>
    Record.toEntries(fields).flatMap(([name, { control }]) => {
        const path = [...parent, name];
        const [localValue, baseValue, value] = [local, base, server].map((record) => toRecord(record)[name]);
        const changes = isSame(localValue, baseValue) && !isSame(localValue, value) ? [{ path, value }] : [];
        return control._tag === 'Record' ? listServerChanges(control.fields, localValue, baseValue, value, path) : changes;
    });

// --- [SCHEMA]

const normalizeIssues = (issues: readonly StandardSchema.StandardSchemaV1.Issue[]): typeof Issues.Type =>
    issues.map(({ path = [], message }) => ({ path: path.map((segment) => (Predicate.hasProperty(segment, 'key') ? segment.key : segment)).map((segment) => (Predicate.isNumber(segment) ? segment : String(segment))), message }));

const formatIssue = (locale: Intl.Locale | undefined) => {
    const { required } = text(locale);
    const format = SchemaIssue.makeFormatterStandardSchemaV1({ leafHook: (issue) => (issue._tag === 'MissingKey' && issue.annotations?.messageMissingKey === undefined ? required : SchemaIssue.defaultLeafHook(issue)) });
    return (issue: SchemaIssue.Issue) => normalizeIssues(format(issue).issues);
};

// --- [FIELDS]

interface FieldContext<Msg> {
    readonly send: (edit: Edit) => Msg;
    readonly draft: Draft;
    readonly locale: Intl.Locale | undefined;
    readonly issues: typeof Issues.Type;
    readonly warnings: typeof Issues.Type;
    readonly isBusy: (path: Path) => boolean;
}

const listMessages = (issues: typeof Issues.Type, path: Path) => issues.filter((issue) => Equal.equals(issue.path, path)).map(Struct.get('message'));

const describeField = <Msg>(context: FieldContext<Msg>, definition: RecordFields[string], value: unknown, path: Path, label = definition.title): DraftField<unknown, Msg> => {
    const { send, draft, locale, issues, warnings, isBusy } = context;
    const labels = text(locale);
    const commit = (next: unknown) => send(Edit.Committed({ path, value: next }));
    const field = {
        key: identify(draft, path).join('.'),
        path,
        label,
        description: definition.description,
        required: definition.required,
        busy: isBusy(path),
        value: value ?? null,
        errors: listMessages(issues, path),
        warnings: listMessages(warnings, path),
        definition,
        onUpdate: (next: unknown) => send(Edit.Updated({ path, value: next })),
        onCommit: commit,
        onBlur: send(Edit.Blurred({ path })),
        onClear: definition.required ? undefined : commit(undefined),
    };
    const describeFields = (fields: RecordFields) => Record.map(fields, (child, name) => describeField(context, child, toRecord(value)[name], [...path, name]));
    return Match.value(definition.control).pipe(
        Match.tag('Record', ({ fields }) => ({ ...field, fields: describeFields(fields) })),
        Match.tag('Union', ({ tag, cases }) => {
            const selected = toRecord(value)[tag] ?? null;
            const names = Struct.keys(cases);
            const tagPath = [...path, tag];
            const select = (next: unknown) => send(Edit.Committed({ path: tagPath, value: next, replaced: path }));
            return {
                ...field,
                tag: { ...field, key: `${field.key}.${tag}`, path: tagPath, value: selected, options: names.map((name) => ({ value: name, label: name })), onUpdate: select, onCommit: select },
                cases: Option.match(
                    Array.findFirst(names, (name) => name === selected),
                    { onNone: () => ({}), onSome: (name) => ({ [name]: { ...field, fields: describeFields(cases[name] ?? {}) } }) },
                ),
            };
        }),
        Match.tag('List', ({ item, limits }) => {
            const items = toItems(value);
            const digits = new Intl.NumberFormat(locale);
            const insert = (added: unknown = item.control._tag === 'Record' || item.control._tag === 'Union' ? {} : undefined, before?: number) => send(Edit.Inserted({ path, value: added, before }));
            return {
                ...field,
                insert,
                add: items.length < Number(limits.maximum?.value ?? Number.POSITIVE_INFINITY) ? { id: `${field.key}.add`, label: labels.add, message: insert() } : undefined,
                rows: items.map((rowValue, index) => {
                    const row = describeField(context, item, rowValue, [...path, index], `${label} ${digits.format(index + 1)}`);
                    const move = (by: -1 | 1, name: string) => (index + by < 0 || index + by >= items.length ? undefined : { id: `${row.key}.${by}`, label: name, message: send(Edit.Moved({ path, index, by })) });
                    return { key: row.key, field: row, remove: items.length > Number(limits.minimum?.value ?? 0) ? { id: `${row.key}.remove`, label: labels.remove, message: send(Edit.Removed({ path, index })) } : undefined, earlier: move(-1, labels.earlier), later: move(1, labels.later) };
                }),
            };
        }),
        Match.orElse(() => ({ ...field, options: definition.options })),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const isWork = (work: unknown): work is (change: { readonly value: unknown; readonly changed: Record.ReadonlyRecord<string, unknown> }) => Command.Unmatched<unknown, unknown, never, 'Effect'> => Predicate.isFunction(work);

const isIssueMapper = (toIssues: unknown): toIssues is (error: unknown) => readonly StandardSchema.StandardSchemaV1.Issue[] => Predicate.isFunction(toIssues);

const isSubmit = (submit: unknown): submit is (value: unknown, details: { readonly skipped: readonly string[] }) => unknown => Predicate.isFunction(submit);

const unsaved = <F>(isCallback: Predicate.Refinement<unknown, F>, expected: string) =>
    Schema.declare((value: unknown): value is F | undefined => value === undefined || isCallback(value), { expected, toCodecJson: () => Schema.link<F | undefined>()(Schema.Null, SchemaTransformation.transform<F | undefined, null>({ decode: () => undefined, encode: () => null })) });

const FormProps = Schema.Struct({ id: Schema.String, title: Schema.optional(Schema.String), value: Schema.optional(Values), draft: Schema.optional(Draft), commit: Schema.Literals(['submit', 'field']), save: unsaved(isWork, 'a save'), toIssues: unsaved(isIssueMapper, 'a mapping of errors to issues') });

const FormEvents = UiSchema.TaggedEnum({ Submitted: { value: Schema.Unknown, skipped: Schema.Array(Schema.String) }, ChangedDraft: { draft: Draft } });

const FormMessage = UiSchema.TaggedEnum({
    Edited: { edit: Edit },
    Requested: { request: Schema.Literals(['save', 'discard']) },
    Received: { value: Values },
    Restored: { draft: Draft },
    Accepted: {},
    Refused: { issues: Issues },
    Stepped: { by: Schema.Literals([-1, 1]), skips: Schema.Boolean },
    Focused: { path: Schema.Array(Schema.PropertyKey) },
});

type FormMessage = typeof FormMessage.Type;

const FormModel = Schema.Struct({ draft: Draft, saved: Values, sent: Schema.NullOr(Draft), pending: Schema.Array(Schema.String), step: Schema.Natural, skipped: Schema.Array(Schema.String) });

type FormModel = typeof FormModel.Type;

type Codecs = Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>;

const SchemaForm = {
    of: <const Fields extends Codecs>(schema: Schema.Struct<Fields>, view: (h: Localized<FormMessage>, form: Form<Fields, FormMessage>) => readonly View.Input<FormMessage>[], { mode = 'edited', warnings, steps }: Options = {}) => {
        const { fields: codecs }: { readonly fields: Codecs } = schema;
        const fieldDefinitions: RecordFields = RecordFields({ fields: codecs });
        const names = Struct.keys(fieldDefinitions);
        const decodeValue = Schema.decodeUnknownResult(Schema.toType(schema), { errors: 'all' });
        const decode = Function.memoize((value: object) => decodeValue(value));
        const normalizeValue = (value: object) => toRecord(Result.getOrElse(decode(value), () => value));
        const getErrors = (value: object, locale?: Intl.Locale) => Result.match(decode(value), { onSuccess: () => [], onFailure: ({ issue }) => formatIssue(locale)(issue) });
        const findChangedNames = (a: unknown, b: unknown) => names.filter((name) => !isSame(toRecord(a)[name], toRecord(b)[name]));
        const plan = steps === 'each' ? names.map((name) => ({ title: fieldDefinitions[name]?.title ?? name, fields: [name], optional: fieldDefinitions[name]?.required !== true })) : (steps ?? [{ title: '', fields: names, optional: false }]);
        const getStatus = ({ sent, draft, saved }: FormModel) =>
            Match.value({ waiting: sent !== null, hasFailed: Array.isReadonlyArrayNonEmpty(listIssues(draft)) || (draft.isSubmitted && Result.isFailure(decode(draft.value))), edited: findChangedNames(normalizeValue(draft.value), saved).length > 0 }).pipe(
                Match.withReturnType<typeof UnsavedChangesGuard.Status.Type>(),
                Match.when({ waiting: true }, () => 'saving'),
                Match.when({ hasFailed: true }, () => 'failed'),
                Match.when({ edited: true }, () => 'edited'),
                Match.orElse(() => 'saved'),
            );

        function typeFields(fields: Record.ReadonlyRecord<string, InputField<unknown, FormMessage>>): FormFields<Fields, FormMessage>;
        function typeFields(fields: unknown): unknown {
            return fields;
        }

        const FormComponent = Html.component({ name: 'SchemaForm', props: FormProps, model: FormModel, message: FormMessage, events: FormEvents, reads: { locale: { provider: LocaleKey, optional: true } } }).make({
            init: ({ props }) => ({ draft: props.draft ?? createDraft(props.value), saved: normalizeValue(props.value ?? {}), sent: null, pending: [], step: 0, skipped: [] }),
            onPropsChange: ({ value = {}, draft }, previous) => {
                const restored = draft === undefined || draft === previous.draft ? undefined : FormMessage.Restored({ draft });
                return findChangedNames(value, previous.value ?? {}).length === 0 ? restored : FormMessage.Received({ value });
            },
            update: ($, message) => {
                const { model, props } = $;
                const setModel = (next: FormModel) => {
                    const status = getStatus(next);
                    const update = $.set(next).emit(...(next.draft === model.draft || next.draft === props.draft ? [] : [FormEvents.ChangedDraft({ draft: next.draft })]));
                    return status === getStatus(model) ? update : update.run(UnsavedChangesGuard.setStatus(props.id, status));
                };
                const submit = (draft: Draft, from: FormModel = model) =>
                    Result.match(decode(draft.value), {
                        onFailure: ({ issue }) => {
                            const [first] = formatIssue($.reads.locale)(issue);
                            const next = setModel({ ...from, draft: { ...draft, isSubmitted: true } });
                            return first === undefined || props.commit === 'field' ? next : next.run(InputField.Focus.make({ container: FormRef, path: first.path }));
                        },
                        onSuccess: (value) => {
                            const pending = findChangedNames(value, from.saved);
                            const { save, toIssues } = props;
                            const canSave = from.sent === null && pending.length > 0;
                            const saveCommand = save === undefined || !canSave ? undefined : save({ value, changed: Struct.pick(toRecord(value), pending) });
                            const settledUpdate = setModel({ ...from, draft });
                            const submittedUpdate = save === undefined ? settledUpdate.emit(FormEvents.Submitted({ value, skipped: from.skipped })) : settledUpdate;
                            return saveCommand === undefined
                                ? submittedUpdate
                                : setModel({ ...from, draft: { ...draft, isSubmitted: true }, sent: draft, pending }).run(
                                      saveCommand.pipe(
                                          Command.match({ onSuccess: () => FormMessage.Accepted(), onFailure: (error) => FormMessage.Refused({ issues: Array.match(normalizeIssues(toIssues?.(error) ?? []), { onEmpty: () => [{ path: [], message: text($.reads.locale).problem }], onNonEmpty: Function.identity }) }) }),
                                      ),
                                  );
                        },
                    });
                return FormMessage.match(message, {
                    Edited: ({ edit }) => {
                        const draft = applyEdit(model.draft, edit, mode);
                        const isCommitted = edit._tag !== 'Updated' && edit._tag !== 'Blurred';
                        const next = props.commit === 'field' && isCommitted ? submit(draft) : setModel({ ...model, draft });
                        return Option.match(rowPathAfter(draft, edit), { onNone: () => next, onSome: (path) => next.run(InputField.Focus.make({ container: FormRef, path })) });
                    },
                    Requested: ({ request }) => (request === 'save' ? submit({ ...model.draft, issues: dropIssues(model.draft.issues, []) }) : setModel({ ...model, draft: createDraft(model.sent?.value ?? model.saved), step: 0, skipped: [] })),
                    Received: ({ value }) => {
                        const draft = listServerChanges(fieldDefinitions, model.draft.value, model.sent?.value ?? model.saved, value).reduce((current, change) => write(current, change.path, change.value), model.draft);
                        return setModel({ ...model, saved: normalizeValue(value), sent: model.sent === null ? null : createDraft(value), draft });
                    },
                    Restored: ({ draft }) => (draft === model.draft ? model : setModel({ ...model, draft })),
                    Accepted: () => {
                        const savedModel = { ...model, saved: normalizeValue(model.sent?.value ?? model.saved), sent: null, pending: [], draft: { ...model.draft, edited: HashSet.empty<Path>(), revealed: HashSet.empty<Path>(), issues: [], isSubmitted: false } };
                        return props.commit === 'field' && findChangedNames(normalizeValue(model.draft.value), savedModel.saved).length > 0 ? submit(model.draft, savedModel) : setModel(savedModel);
                    },
                    Refused: ({ issues }) => {
                        const sent = model.sent ?? model.draft;
                        const refusedNames = props.commit === 'field' ? model.pending.filter((name) => isSame(model.draft.value[name], sent.value[name])) : [];
                        const draft = refusedNames.reduce((current, name) => write(current, [name], model.saved[name]), model.draft);
                        return setModel({ ...model, sent: null, pending: [], draft: { ...draft, isSubmitted: props.commit === 'submit' && draft.isSubmitted, issues: issues.map((issue) => ({ ...issue, path: identify(sent, issue.path) })) } });
                    },
                    Stepped: ({ by, skips }) => {
                        const { fields = [] } = plan[model.step] ?? {};
                        const stepErrors = getErrors(model.draft.value).filter(({ path: [head] }) => fields.includes(String(head)));
                        const skipped = Array.dedupe([...model.skipped.filter((name) => !fields.includes(name)), ...(skips ? fields : [])]);
                        const draft = skips ? fields.reduce((current, name) => write(current, [name], undefined), model.draft) : model.draft;
                        const next = { ...model, draft, skipped, step: model.step + by };
                        const [first] = by === 1 && !skips ? stepErrors : [];
                        return Match.value(first).pipe(
                            Match.when(Match.undefined, () => (by === 1 && model.step === plan.length - 1 ? submit(draft, { ...model, skipped }) : setModel(next))),
                            Match.orElse(({ path }) => setModel({ ...model, draft: { ...draft, revealed: stepErrors.reduce((revealed, issue) => HashSet.add(revealed, identify(draft, issue.path)), draft.revealed) } }).run(InputField.Focus.make({ container: FormRef, path }))),
                        );
                    },
                    Focused: ({ path }) => $.run(InputField.Focus.make({ container: FormRef, path })),
                });
            },
            subscriptions: ({ props: { id, title }, model }) => [Subscription.make('unsaved-changes', [id, title ?? ''], () => Stream.map(UnsavedChangesGuard.register({ id, title, status: getStatus(model) }), (request) => FormMessage.Requested({ request })))],
            view: (h, model) => {
                const { draft, step, pending, sent } = model;
                const { locale } = h.reads;
                const labels = text(locale);
                const errors = getErrors(draft.value, locale);
                const status = getStatus(model);
                const issues = [...listIssues(draft), ...(draft.isSubmitted ? errors : errors.filter(({ path }) => HashSet.has(draft.revealed, identify(draft, path))))];
                const context: FieldContext<FormMessage> = { send: (edit) => FormMessage.Edited({ edit }), draft, locale, issues, warnings: warnings?.(draft.value) ?? [], isBusy: ([head]) => sent !== null && pending.includes(String(head)) && h.props.commit === 'submit' };
                const fields = Record.map(fieldDefinitions, (definition, name) => describeField(context, definition, draft.value[name], [name]));
                const { title = '', fields: stepFields = [], optional = false } = plan[step] ?? {};
                const form: Form<Fields, FormMessage> = {
                    fields: typeFields(fields),
                    status,
                    isEdited: status !== 'saved',
                    issues: issues.map((issue) => ({ ...issue, label: fieldDefinitions[String(issue.path[0])]?.title })),
                    focus: (path) => FormMessage.Focused({ path }),
                    submit: { id: 'submit', label: labels.save, message: FormMessage.Requested({ request: 'save' }) },
                    reset: { id: 'reset', label: labels.reset, disabled: status === 'saved', message: FormMessage.Requested({ request: 'discard' }) },
                    step: {
                        index: step,
                        count: plan.length,
                        title,
                        fields: Record.values(Struct.pick(fields, stepFields)),
                        back: step === 0 ? undefined : { id: 'back', label: labels.back, message: FormMessage.Stepped({ by: -1, skips: false }) },
                        next: { id: 'next', label: step === plan.length - 1 ? labels.save : labels.next, message: FormMessage.Stepped({ by: 1, skips: false }) },
                        skip: optional ? { id: 'skip', label: labels.skip, message: FormMessage.Stepped({ by: 1, skips: true }) } : undefined,
                    },
                };
                return h.form
                    .ref(FormRef)
                    .attrs({ novalidate: '' })
                    .on('submit', plan.length > 1 ? form.step.next.message : form.submit.message, { preventDefault: true })
                    .children(...view(h, form), h.button.key('implicit-submit').attrs({ type: 'submit', hidden: '', tabindex: '-1' }));
            },
        });

        type Value = Schema.Struct<Fields>['Type'];
        function renderForm<Msg, E = never, R = never>(
            h: Html.H<Msg>,
            options: { readonly key?: string; readonly title?: string | undefined; readonly value?: Partial<Value> | undefined; readonly draft?: Draft | undefined; readonly onDraft?: ((draft: Draft) => Msg) | undefined; readonly commit?: 'submit' | 'field' | undefined } & (
                | { readonly save: (change: { readonly value: Value; readonly changed: Partial<Value> }) => Command.Unmatched<unknown, E, R, 'Effect'>; readonly toIssues?: ((error: E) => readonly StandardSchema.StandardSchemaV1.Issue[]) | undefined; readonly onSubmit?: undefined }
                | { readonly onSubmit: (value: Value, details: { readonly skipped: readonly (keyof Value & string)[] }) => Msg; readonly save?: undefined; readonly toIssues?: undefined }
            ),
        ): View.Child<Msg, R | AtomRegistry.AtomRegistry>;
        function renderForm(
            h: Html.H<unknown>,
            {
                key = 'form',
                value,
                commit = 'submit',
                save,
                toIssues,
                onSubmit,
                onDraft,
                ...props
            }: { readonly key?: string; readonly title?: string | undefined; readonly draft?: Draft | undefined; readonly onDraft?: ((draft: Draft) => unknown) | undefined; readonly commit?: 'submit' | 'field' | undefined } & Readonly<Partial<Record<'value' | 'save' | 'toIssues' | 'onSubmit', unknown>>>,
        ): unknown {
            return FormComponent(h, {
                key,
                props: { ...props, id: h.id(key), value: value === undefined ? undefined : toRecord(value), commit, save: isWork(save) ? save : undefined, toIssues: isIssueMapper(toIssues) ? toIssues : undefined },
                onEmit: { Submitted: ({ value: sent, skipped }) => (isSubmit(onSubmit) ? onSubmit(sent, { skipped }) : undefined), ChangedDraft: ({ draft }) => onDraft?.(draft) },
            });
        }
        return Object.assign(renderForm, { Draft });
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaForm };
