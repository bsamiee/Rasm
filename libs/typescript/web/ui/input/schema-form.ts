import { LocaleKey } from '@rasm/intl/locale-key';
import { translate } from '@rasm/intl/translate';
import { RecordFields } from '@rasm/records/fields';
import { Array, Effect, Equal, Function, Match, Option, Predicate, Record, Result, Schema, SchemaIssue, SchemaTransformation, Stream, Struct } from 'effect';
import type { AtomRegistry } from 'effect/reactivity';
import { Command, Subscription, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import type { ListItem } from '#/display/list-item';
import { InputField } from '#/input/field';
import { schemaOptions } from '#/input/schema-options';
import { UnsavedChangesGuard } from '#/input/unsaved-changes-guard';
import type { Localized } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

type Described = RecordFields<Record.ReadonlyRecord<string, unknown>>[string];

type Path = readonly (string | number)[];

const Path = Schema.Array(Schema.Union([Schema.String, Schema.Natural]));

interface FieldState {
    readonly id: number;
    readonly isEdited: boolean;
    readonly isTouched: boolean;
    readonly isRevealed: boolean;
    readonly serverErrors: readonly string[];
    readonly children: Record.ReadonlyRecord<string, FieldState>;
    readonly rows: readonly FieldState[];
}

const FieldState: Schema.Codec<FieldState> = Schema.Struct({
    id: Schema.Natural,
    isEdited: Schema.Boolean,
    isTouched: Schema.Boolean,
    isRevealed: Schema.Boolean,
    serverErrors: Schema.Array(Schema.String),
    children: Schema.Record(
        Schema.String,
        Schema.suspend(() => FieldState),
    ),
    rows: Schema.Array(Schema.suspend(() => FieldState)),
});

const Draft = Schema.Struct({ value: Schema.Record(Schema.String, Schema.Unknown), state: FieldState, isSubmitted: Schema.Boolean });

type Draft = typeof Draft.Type;

const Edit = UiSchema.TaggedEnum({
    Updated: { path: Path, value: Schema.Unknown },
    Committed: { path: Path, value: Schema.Unknown },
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
    readonly definition: Described;
    readonly onUpdate: (value: unknown) => Msg;
    readonly onCommit: (value: unknown) => Msg;
}

type FormField<S extends Schema.Top, Msg> = DraftField<NonNullable<S['Type']>, Msg> & Opened<S, Msg>;

type Status = 'saved' | 'edited' | 'saving' | 'failed';

interface FormErrors {
    readonly form?: string | undefined;
    readonly fields?: readonly { readonly path: Path; readonly message: string }[] | undefined;
}

interface Form<Fields extends Schema.Struct.Fields, Msg> {
    readonly fields: FormFields<Fields, Msg>;
    readonly status: Status;
    readonly isEdited: boolean;
    readonly summary: { readonly message: string | undefined; readonly errors: readonly { readonly path: Path; readonly label: string; readonly message: string; readonly focus: Msg }[] };
    readonly submit: FormAction<Msg>;
    readonly reset: FormAction<Msg>;
    readonly step: { readonly index: number; readonly count: number; readonly title: string; readonly fields: readonly DraftField<unknown, Msg>[]; readonly back?: FormAction<Msg> | undefined; readonly next: FormAction<Msg>; readonly skip?: FormAction<Msg> | undefined };
}

interface Options {
    readonly mode?: 'change' | 'blur' | 'submit' | 'edited';
    readonly warnings?: ((value: Record.ReadonlyRecord<string, unknown>) => readonly { readonly path: Path; readonly message: string }[]) | undefined;
    readonly steps?: 'each' | readonly { readonly title: string; readonly fields: readonly string[]; readonly optional?: boolean }[] | undefined;
}

// --- [VALUES] --------------------------------------------------------------------------

const pristine: FieldState = { id: 0, isEdited: false, isTouched: false, isRevealed: false, serverErrors: [], children: {}, rows: [] };

const text = translate(
    'en',
    { required: 'Fill this in', save: 'Save', reset: 'Reset', add: 'Add', remove: 'Remove', earlier: 'Move up', later: 'Move down', back: 'Back', next: 'Next', skip: 'Skip', problem: 'This could not be saved' },
    {
        ar: { required: 'املأ هذا الحقل', save: 'حفظ', reset: 'إعادة ضبط', add: 'إضافة', remove: 'إزالة', earlier: 'نقل لأعلى', later: 'نقل لأسفل', back: 'رجوع', next: 'التالي', skip: 'تخطٍ', problem: 'تعذر الحفظ' },
        fa: { required: 'این را پر کنید', save: 'ذخیره', reset: 'بازنشانی', add: 'افزودن', remove: 'حذف', earlier: 'انتقال به بالا', later: 'انتقال به پایین', back: 'بازگشت', next: 'بعدی', skip: 'رد شدن', problem: 'ذخیره نشد' },
    },
);

const revealsError: Record.ReadonlyRecord<NonNullable<Options['mode']>, (state: FieldState) => boolean> = { change: ({ isEdited }) => isEdited, blur: ({ isTouched }) => isTouched, submit: Function.constFalse, edited: ({ isEdited, isTouched }) => isEdited && isTouched };

const FormRef = Html.ref('SchemaForm', 'form');

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAFT]

interface FieldNode {
    readonly value: unknown;
    readonly state: FieldState;
}

const toItems = (value: unknown): readonly unknown[] => (Array.isArray(value) ? value : []);

const toRecord = (value: unknown): Record.ReadonlyRecord<string, unknown> => (Predicate.isReadonlyObject(value) ? { ...value } : {});

const getRowStates = (value: unknown, { rows }: FieldState): readonly FieldState[] => toItems(value).map((_, index) => rows[index] ?? { ...pristine, id: index });

const getChild = ({ value, state }: FieldNode, key: string | number): FieldNode => (Predicate.isNumber(key) ? { value: toItems(value)[key], state: getRowStates(value, state)[key] ?? pristine } : { value: toRecord(value)[key], state: state.children[key] ?? pristine });

const change = (node: FieldNode, [head, ...rest]: Path, step: (node: FieldNode) => FieldNode): FieldNode => {
    const child = head === undefined ? node : change(getChild(node, head), rest, step);
    return Match.value(head).pipe(
        Match.when(Match.undefined, () => step(node)),
        Match.when(Match.number, (index) => ({ value: toItems(node.value).with(index, child.value), state: { ...node.state, rows: getRowStates(node.value, node.state).with(index, child.state) } })),
        Match.orElse((name) => ({ value: child.value === undefined ? Struct.omit(toRecord(node.value), [name]) : { ...toRecord(node.value), [name]: child.value }, state: { ...node.state, children: { ...node.state.children, [name]: child.state } } })),
    );
};

const changeRows = (rows: <A>(items: readonly A[], item: A) => readonly A[], value?: unknown) => (node: FieldNode) => {
    const states = getRowStates(node.value, node.state);
    const id = states.reduce((largest, state) => Math.max(largest, state.id), -1) + 1;
    return { value: rows(toItems(node.value), value), state: { ...node.state, isEdited: true, isTouched: true, serverErrors: [], rows: rows(states, { ...pristine, id }) } };
};

const applyEdit = (draft: Draft, edit: Edit, mode: Options['mode'] = 'edited'): Draft => {
    const writeValue = (value: unknown, isCommitted: boolean) => (node: FieldNode) => ({ value, state: { ...node.state, isEdited: true, isTouched: isCommitted || (node.state.isTouched && mode !== 'edited'), isRevealed: false, serverErrors: [] } });
    const step = Edit.match(edit, {
        Updated: ({ value }) => writeValue(value, false),
        Committed: ({ value }) => writeValue(value, true),
        Blurred: () => (node: FieldNode) => ({ ...node, state: { ...node.state, isTouched: true } }),
        Inserted: ({ value, before = Number.MAX_SAFE_INTEGER }) => changeRows((items, item) => items.toSpliced(before, 0, item), value),
        Removed: ({ index }) => changeRows((items) => items.toSpliced(index, 1)),
        Moved: ({ index, by }) => changeRows((items) => items.toSpliced(index, 1).toSpliced(index + by, 0, ...items.slice(index, index + 1))),
    });
    const { value, state } = change(draft, edit.path, step);
    return { ...draft, value: toRecord(value), state };
};

const createDraft = (value: Record.ReadonlyRecord<string, unknown> = {}): Draft => ({ value, state: pristine, isSubmitted: false });

const locate = (sent: FieldNode, current: FieldNode, path: Path): Option.Option<Path> => {
    const [key, ...rest] = path;
    const find = (name: string | number): Option.Option<string | number> => (Predicate.isNumber(name) ? Array.findFirstIndex(getRowStates(current.value, current.state), ({ id }) => id === getChild(sent, name).state.id) : Option.some(name));
    return key === undefined ? Option.some([]) : Option.flatMap(find(key), (name) => Option.map(locate(getChild(sent, key), getChild(current, name), rest), (tail) => [name, ...tail]));
};

const applyErrors = (draft: Draft, sent: Draft, errors: NonNullable<FormErrors['fields']>): Draft =>
    errors.reduce(
        (current: Draft, { path, message }) =>
            Option.match(locate(sent, current, path), {
                onNone: () => current,
                onSome: (target) => {
                    const { value, state } = change(current, target, (node) => ({ ...node, state: { ...node.state, serverErrors: [...node.state.serverErrors, message] } }));
                    return { ...current, value: toRecord(value), state };
                },
            }),
        draft,
    );

// --- [SCHEMA]

const issues = (locale: Intl.Locale | undefined) => {
    const { required } = text(locale);
    const format = SchemaIssue.makeFormatterStandardSchemaV1({ leafHook: (issue) => (issue._tag === 'MissingKey' && issue.annotations?.messageMissingKey === undefined ? required : SchemaIssue.defaultLeafHook(issue)) });
    return (issue: SchemaIssue.Issue) => format(issue).issues.map(({ path = [], message }) => ({ path: path.map((segment) => (Predicate.hasProperty(segment, 'key') ? segment.key : segment)).map((segment) => (Predicate.isNumber(segment) ? segment : String(segment))), message }));
};

const rowPathAfter = (draft: Draft, edit: Edit): Option.Option<Path> => {
    const lastIndex = (path: Path) => toItems(path.reduce<FieldNode>(getChild, draft).value).length - 1;
    return Match.value(edit).pipe(
        Match.withReturnType<Option.Option<Path>>(),
        Match.tag('Removed', ({ path, index }) => Option.some(lastIndex(path) < 0 ? path : [...path, Math.min(index, lastIndex(path))])),
        Match.tag('Inserted', ({ path, before = Number.POSITIVE_INFINITY }) => Option.some([...path, Math.min(before, lastIndex(path))])),
        Match.orElse(() => Option.none()),
    );
};

const isSame = (a: unknown, b: unknown): boolean => (a instanceof Blob || b instanceof Blob ? a === b : Equal.equals(a, b));

const resetState = (state: FieldState): FieldState => ({ ...pristine, id: state.id, children: Record.map(state.children, resetState), rows: state.rows.map(resetState) });

const merge = (fields: RecordFields<Record.ReadonlyRecord<string, unknown>>, local: FieldNode, base: unknown, server: unknown): FieldNode => {
    const nodes = Record.map(fields, ({ control }, name): FieldNode => {
        const field = getChild(local, name);
        const baseValue = toRecord(base)[name];
        const serverValue = toRecord(server)[name];
        const mergedNode = isSame(field.value, baseValue) ? { value: serverValue, state: resetState(field.state) } : field;
        return control._tag === 'Record' ? merge(control.fields, field, baseValue, serverValue) : mergedNode;
    });
    return { value: { ...toRecord(local.value), ...Record.filter(Record.map(nodes, Struct.get('value')), Predicate.isNotUndefined) }, state: { ...local.state, children: Record.map(nodes, Struct.get('state')) } };
};

const reveal = (draft: Draft, paths: readonly Path[]): Draft => {
    const { value, state } = paths.reduce((node: FieldNode, path) => change(node, path, (field) => ({ ...field, state: { ...field.state, isRevealed: true } })), draft);
    return { ...draft, value: toRecord(value), state };
};

// --- [FIELDS]

interface FieldContext<Msg> {
    readonly send: (edit: Edit) => Msg;
    readonly locale: Intl.Locale | undefined;
    readonly errors: readonly { readonly path: Path; readonly message: string }[];
    readonly warnings: readonly { readonly path: Path; readonly message: string }[];
    readonly showsErrors: (state: FieldState) => boolean;
    readonly busy: (path: Path) => boolean;
}

const messagesFor = (entries: readonly { readonly path: Path; readonly message: string }[], path: Path) => entries.filter((entry) => Equal.equals(entry.path, path)).map(Struct.get('message'));

const describeField = <Msg>(context: FieldContext<Msg>, definition: Described, node: FieldNode, path: Path, label = definition.title): DraftField<unknown, Msg> => {
    const { send, locale, errors, warnings, showsErrors, busy } = context;
    const { value, state } = node;
    const labels = text(locale);
    const record = {
        key: path.join('.'),
        path,
        label,
        description: definition.description,
        required: definition.required,
        busy: busy(path),
        value: value ?? null,
        errors: [...state.serverErrors, ...(showsErrors(state) ? messagesFor(errors, path) : [])],
        warnings: messagesFor(warnings, path),
        definition,
        onUpdate: (next: unknown) => send(Edit.Updated({ path, value: next })),
        onCommit: (next: unknown) => send(Edit.Committed({ path, value: next })),
        onBlur: send(Edit.Blurred({ path })),
        onClear: definition.required ? undefined : send(Edit.Committed({ path, value: undefined })),
    };
    const childFields = (fields: RecordFields<Record.ReadonlyRecord<string, unknown>>) => Record.map(fields, (field, name) => describeField(context, field, getChild(node, name), [...path, name]));
    return Match.value(definition.control).pipe(
        Match.tag('Record', ({ fields }) => ({ ...record, fields: childFields(fields) })),
        Match.tag('Union', ({ tag, cases }) => {
            const selected = getChild(node, tag);
            const names = Struct.keys(cases);
            const caseName = Array.findFirst(names, (name) => name === selected.value);
            return {
                ...record,
                tag: {
                    ...record,
                    key: [...path, tag].join('.'),
                    path: [...path, tag],
                    value: selected.value ?? null,
                    options: names.map((name) => ({ value: name, label: name })),
                    onUpdate: (next: unknown) => send(Edit.Committed({ path: [...path, tag], value: next })),
                    onCommit: (next: unknown) => send(Edit.Committed({ path: [...path, tag], value: next })),
                },
                cases: Option.match(caseName, { onNone: () => ({}), onSome: (name) => ({ [name]: { ...record, fields: childFields(cases[name] ?? {}) } }) }),
            };
        }),
        Match.tag('List', ({ item, limits }) => {
            const states = getRowStates(value, state);
            const least = Number(limits.minimum?.value ?? 0);
            const most = Number(limits.maximum?.value ?? Number.POSITIVE_INFINITY);
            const digits = new Intl.NumberFormat(locale);
            const move = (index: number, by: -1 | 1) => (index + by < 0 || index + by >= states.length ? undefined : { id: `${record.key}.${states[index]?.id}.${by}`, label: by === -1 ? labels.earlier : labels.later, message: send(Edit.Moved({ path, index, by })) });
            const insert = (fresh: unknown = item.control._tag === 'Record' || item.control._tag === 'Union' ? {} : undefined, before?: number) => send(Edit.Inserted({ path, value: fresh, before }));
            return {
                ...record,
                insert,
                add: states.length < most ? { id: `${record.key}.add`, label: labels.add, message: insert() } : undefined,
                rows: states.map(({ id }, index) => ({
                    key: `${id}`,
                    field: { ...describeField(context, item, getChild(node, index), [...path, index], `${label} ${digits.format(index + 1)}`), key: `${id}` },
                    remove: states.length > least ? { id: `${record.key}.${id}.remove`, label: labels.remove, message: send(Edit.Removed({ path, index })) } : undefined,
                    earlier: move(index, -1),
                    later: move(index, 1),
                })),
            };
        }),
        Match.orElse(() => ({ ...record, options: schemaOptions(definition) })),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const isWork = (work: unknown): work is (change: { readonly value: unknown; readonly changed: Record.ReadonlyRecord<string, unknown> }) => Command.Unmatched<unknown, unknown, never, 'Effect'> => Predicate.isFunction(work);

const isErrorMapper = (toErrors: unknown): toErrors is (error: unknown) => FormErrors => Predicate.isFunction(toErrors);

const isSubmit = (submit: unknown): submit is (value: unknown, details: { readonly skipped: readonly string[] }) => unknown => Predicate.isFunction(submit);

const Values = Schema.Record(Schema.String, Schema.Unknown);

const unsaved = <F>(isCallback: Predicate.Refinement<unknown, F>, expected: string) =>
    Schema.declare((value: unknown): value is F | undefined => value === undefined || isCallback(value), { expected, toCodecJson: () => Schema.link<F | undefined>()(Schema.Null, SchemaTransformation.transform<F | undefined, null>({ decode: () => undefined, encode: () => null })) });

const FormProps = Schema.Struct({ id: Schema.String, title: Schema.optional(Schema.String), value: Schema.optional(Values), commit: Schema.Literals(['submit', 'field']), save: unsaved(isWork, 'a save'), toErrors: unsaved(isErrorMapper, 'a refusal') });

const FormEvents = UiSchema.TaggedEnum({ Submitted: { value: Schema.Unknown, skipped: Schema.Array(Schema.String) } });

const FormMessage = UiSchema.TaggedEnum({
    Edited: { edit: Edit },
    Requested: { request: Schema.Literals(['save', 'discard']) },
    Received: { value: Values },
    Accepted: {},
    Refused: { form: Schema.optional(Schema.String), fields: Schema.Array(Schema.Struct({ path: Path, message: Schema.String })) },
    Stepped: { by: Schema.Literals([-1, 1]), skips: Schema.Boolean },
    Focused: { path: Path },
});

type FormMessage = typeof FormMessage.Type;

const FormModel = Schema.Struct({ draft: Draft, saved: Values, sent: Schema.NullOr(Draft), pending: Schema.Array(Schema.String), formError: Schema.NullOr(Schema.String), step: Schema.Natural, skipped: Schema.Array(Schema.String) });

type FormModel = typeof FormModel.Type;

const hasServerErrors = ({ serverErrors, children, rows }: FieldState): boolean => serverErrors.length > 0 || Record.some(children, hasServerErrors) || rows.some(hasServerErrors);

type Codecs = Record.ReadonlyRecord<string, Schema.ConstraintCodec<unknown, unknown>>;

const SchemaForm = {
    of: <const Fields extends Codecs>(schema: Schema.Struct<Fields>, view: (h: Localized<FormMessage>, form: Form<Fields, FormMessage>) => readonly View.Input<FormMessage>[], { mode = 'edited', warnings, steps }: Options = {}) => {
        const { fields: codecs }: { readonly fields: Codecs } = schema;
        const fieldDefinitions: Record.ReadonlyRecord<string, Described> = RecordFields({ fields: codecs });
        const names = Struct.keys(fieldDefinitions);
        const decodeValue = Schema.decodeUnknownResult(Schema.toType(schema), { errors: 'all' });
        const decode = Function.memoize((value: object) => decodeValue(value));
        const normalizeValue = (value: object) => toRecord(Result.getOrElse(decode(value), () => value));
        const getErrors = (value: object, locale?: Intl.Locale) => Result.match(decode(value), { onSuccess: () => [], onFailure: ({ issue }) => issues(locale)(issue) });
        const findChangedNames = (a: unknown, b: unknown) => names.filter((name) => !isSame(toRecord(a)[name], toRecord(b)[name]));
        const plan = steps === 'each' ? names.map((name) => ({ title: fieldDefinitions[name]?.title ?? name, fields: [name], optional: fieldDefinitions[name]?.required !== true })) : (steps ?? [{ title: '', fields: names, optional: false }]);
        const getStatus = ({ sent, formError, draft, saved }: FormModel) =>
            Match.value({ waiting: sent !== null, hasFailed: formError !== null || hasServerErrors(draft.state) || (draft.isSubmitted && Result.isFailure(decode(draft.value))), edited: findChangedNames(normalizeValue(draft.value), saved).length > 0 }).pipe(
                Match.withReturnType<Status>(),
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
            init: ({ props }) => ({ draft: createDraft(props.value), saved: normalizeValue(props.value ?? {}), sent: null, pending: [], formError: null, step: 0, skipped: [] }),
            onPropsChange: ({ value = {} }, previous) => (findChangedNames(value, previous.value ?? {}).length === 0 ? undefined : FormMessage.Received({ value })),
            update: ($, message) => {
                const { model, props } = $;
                const setModel = (next: FormModel) => {
                    const status = getStatus(next);
                    return status === getStatus(model) ? $.set(next) : $.set(next).run(UnsavedChangesGuard.setStatus(props.id, status));
                };
                const submit = (draft: Draft, from: FormModel = model) =>
                    Result.match(decode(draft.value), {
                        onFailure: ({ issue }) => {
                            const [first] = issues($.reads.locale)(issue);
                            const next = setModel({ ...from, draft: { ...draft, isSubmitted: true } });
                            return first === undefined || props.commit === 'field' ? next : next.run(InputField.Focus.make({ container: FormRef, path: first.path }));
                        },
                        onSuccess: (value) => {
                            const pending = findChangedNames(value, from.saved);
                            const { save, toErrors } = props;
                            const canSave = from.sent === null && pending.length > 0;
                            const saveCommand = save === undefined || !canSave ? undefined : save({ value, changed: Struct.pick(toRecord(value), pending) });
                            const settledUpdate = setModel({ ...from, draft });
                            const submittedUpdate = save === undefined ? settledUpdate.emit(FormEvents.Submitted({ value, skipped: from.skipped })) : settledUpdate;
                            return saveCommand === undefined
                                ? submittedUpdate
                                : setModel({ ...from, draft: { ...draft, isSubmitted: true }, sent: draft, pending, formError: null }).run(
                                      saveCommand.pipe(
                                          Command.match({
                                              onSuccess: () => FormMessage.Accepted(),
                                              onFailure: (error) => {
                                                  const { form, fields = [] } = toErrors?.(error) ?? {};
                                                  return FormMessage.Refused({ form: form ?? (fields.length === 0 ? text($.reads.locale).problem : undefined), fields });
                                              },
                                          }),
                                      ),
                                  );
                        },
                    });
                return FormMessage.match(message, {
                    Edited: ({ edit }) => {
                        const draft = applyEdit(model.draft, edit, mode);
                        const isCommitted = edit._tag !== 'Updated' && edit._tag !== 'Blurred';
                        const next = props.commit === 'field' && isCommitted ? submit(draft, { ...model, formError: null }) : setModel({ ...model, formError: null, draft });
                        return Option.match(rowPathAfter(draft, edit), { onNone: () => next, onSome: (path) => next.run(InputField.Focus.make({ container: FormRef, path })) });
                    },
                    Requested: ({ request }) => (request === 'save' ? submit(model.draft, { ...model, formError: null }) : setModel({ ...model, draft: createDraft(model.sent?.value ?? model.saved), formError: null, step: 0, skipped: [] })),
                    Received: ({ value }) => {
                        const { value: mergedValue, state } = merge(fieldDefinitions, model.draft, model.sent?.value ?? model.saved, value);
                        return setModel({ ...model, saved: normalizeValue(value), sent: model.sent === null ? null : createDraft(value), draft: { ...model.draft, value: toRecord(mergedValue), state } });
                    },
                    Accepted: () => {
                        const savedModel = { ...model, saved: normalizeValue(model.sent?.value ?? model.saved), sent: null, pending: [], draft: { ...model.draft, isSubmitted: false, state: resetState(model.draft.state) } };
                        return props.commit === 'field' && findChangedNames(normalizeValue(model.draft.value), savedModel.saved).length > 0 ? submit(model.draft, savedModel) : setModel(savedModel);
                    },
                    Refused: ({ form, fields }) => {
                        const draftWithErrors = applyErrors(model.draft, model.sent ?? model.draft, fields);
                        const revertedValues = Struct.pick(
                            model.saved,
                            model.pending.filter((name) => isSame(draftWithErrors.value[name], model.sent?.value[name])),
                        );
                        return setModel({ ...model, sent: null, pending: [], formError: form ?? null, draft: props.commit === 'field' ? { ...draftWithErrors, isSubmitted: false, value: { ...draftWithErrors.value, ...revertedValues } } : draftWithErrors });
                    },
                    Stepped: ({ by, skips }) => {
                        const { fields = [] } = plan[model.step] ?? {};
                        const stepErrors = getErrors(model.draft.value).filter(({ path: [head] }) => fields.includes(String(head)));
                        const skipped = Array.dedupe([...model.skipped.filter((name) => !fields.includes(name)), ...(skips ? fields : [])]);
                        const draft = skips ? { ...model.draft, value: Struct.omit(model.draft.value, fields) } : model.draft;
                        const next = { ...model, draft, skipped, step: model.step + by };
                        const [first] = by === 1 && !skips ? stepErrors : [];
                        return Match.value(first).pipe(
                            Match.when(Match.undefined, () => (by === 1 && model.step === plan.length - 1 ? submit(draft, { ...model, skipped }) : setModel(next))),
                            Match.orElse(({ path }) => setModel({ ...model, draft: reveal(model.draft, stepErrors.map(Struct.get('path'))) }).run(InputField.Focus.make({ container: FormRef, path }))),
                        );
                    },
                    Focused: ({ path }) => $.run(InputField.Focus.make({ container: FormRef, path })),
                });
            },
            subscriptions: ({ props: { id, title } }) => [
                Subscription.make('unsaved-changes', [id, title ?? ''], () =>
                    Stream.unwrap(
                        Effect.map(
                            UnsavedChangesGuard.register({ id, title }),
                            Stream.map((request) => FormMessage.Requested({ request })),
                        ),
                    ),
                ),
            ],
            view: (h, model) => {
                const { draft, step, pending, sent } = model;
                const { locale } = h.reads;
                const labels = text(locale);
                const errors = getErrors(draft.value, locale);
                const status = getStatus(model);
                const context: FieldContext<FormMessage> = {
                    send: (edit) => FormMessage.Edited({ edit }),
                    locale,
                    errors,
                    warnings: warnings?.(draft.value) ?? [],
                    showsErrors: (state) => draft.isSubmitted || state.isRevealed || revealsError[mode](state),
                    busy: ([head]) => sent !== null && pending.includes(String(head)) && h.props.commit === 'submit',
                };
                const fields = Record.map(fieldDefinitions, (field, name) => describeField(context, field, getChild(draft, name), [name]));
                const { title = '', fields: stepFields = [], optional = false } = plan[step] ?? {};
                const form: Form<Fields, FormMessage> = {
                    fields: typeFields(fields),
                    status,
                    isEdited: status !== 'saved',
                    summary: { message: model.formError ?? undefined, errors: (draft.isSubmitted ? errors : []).map(({ path, message }) => ({ path, label: fieldDefinitions[String(path[0])]?.title ?? '', message, focus: FormMessage.Focused({ path }) })) },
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
        function renderForm<Msg, R = never>(
            h: Html.H<Msg>,
            options: { readonly key?: string; readonly title?: string | undefined; readonly value?: Partial<Value> | undefined; readonly commit?: 'submit' | 'field' | undefined } & (
                | { readonly save: (change: { readonly value: Value; readonly changed: Partial<Value> }) => Command.Unmatched<unknown, unknown, R, 'Effect'>; readonly toErrors?: ((error: unknown) => FormErrors) | undefined; readonly onSubmit?: undefined }
                | { readonly onSubmit: (value: Value, details: { readonly skipped: readonly (keyof Value & string)[] }) => Msg; readonly save?: undefined; readonly toErrors?: undefined }
            ),
        ): View.Child<Msg, R | AtomRegistry.AtomRegistry>;
        function renderForm(
            h: Html.H<unknown>,
            { key = 'form', title, value, commit = 'submit', save, toErrors, onSubmit }: { readonly key?: string; readonly title?: string | undefined; readonly value?: unknown; readonly commit?: 'submit' | 'field' | undefined; readonly save?: unknown; readonly toErrors?: unknown; readonly onSubmit?: unknown },
        ): unknown {
            return FormComponent(h, {
                key,
                props: { id: h.id(key), title, value: value === undefined ? undefined : toRecord(value), commit, save: isWork(save) ? save : undefined, toErrors: isErrorMapper(toErrors) ? toErrors : undefined },
                onEmit: { Submitted: ({ value: sent, skipped }) => (isSubmit(onSubmit) ? onSubmit(sent, { skipped }) : undefined) },
            });
        }
        return Object.assign(renderForm, { Draft, createDraft, applyEdit: (draft: Draft, edit: Edit) => applyEdit(draft, edit, mode), submit: (draft: Draft) => Result.mapError(decode(draft.value), () => ({ ...draft, isSubmitted: true })) });
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { type FieldState, type FormErrors, SchemaForm };
