import type { InterfaceDescription } from '@rasm/macos-automation/interface-description';
import { Unmatched } from '@rasm/search/unmatched';
import { Array, Cause, Effect, flow, Match, Option, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import { Notifications } from '#/events/notifications';
import { Photoshop } from '#/scripting/application';
import { canvas } from '#/workspace/canvas';

// --- [TYPES] ---------------------------------------------------------------------------

type Leaf = Pick<InterfaceDescription['containers'][number]['controls'][number], 'kind' | 'role' | 'value' | 'selected'> & { readonly write: (to: unknown) => Option.Option<unknown> };

// --- [MODELS] --------------------------------------------------------------------------

const ActionObject = Schema.StructWithRest(Schema.Struct({ _obj: Schema.String }), [Schema.Record(Schema.String, Schema.Unknown)]);
const ToolOptions = Schema.Struct({ currentToolOptions: ActionObject });
const Enumerated = Schema.Struct({ _enum: Schema.String, _value: Schema.String });
const Unit = Schema.Struct({ _unit: Schema.String, _value: Schema.Finite });

// --- [OPERATIONS] ----------------------------------------------------------------------

const leaf = Match.type<unknown>().pipe(
    Match.withReturnType<Leaf>(),
    Match.when(Match.boolean, (value) => ({ kind: 'toggle', role: typeof value, value: { _tag: 'bool', value }, write: Option.liftPredicate(Predicate.isBoolean) })),
    Match.when(Match.number, (value) => ({ kind: 'number', role: typeof value, value: { _tag: 'real', value }, write: Option.liftPredicate(Predicate.isNumber) })),
    Match.when(Match.string, (value) => ({ kind: 'text', role: typeof value, value: { _tag: 'text', value }, write: Option.liftPredicate(Predicate.isString) })),
    Match.when(Schema.is(Unit), ({ _unit: role, _value: value }) => ({
        kind: 'measure',
        role,
        value: { _tag: 'real', value },
        write: flow(
            Option.liftPredicate(Predicate.isNumber),
            Option.map((number) => ({ _unit: role, _value: number })),
        ),
    })),
    Match.when(Schema.is(Enumerated), ({ _enum: role, _value: value }) => ({
        kind: 'choice',
        role,
        value: { _tag: 'text', value },
        selected: 'attribute',
        write: flow(
            Option.liftPredicate(Predicate.isString),
            Option.map((text) => ({ _enum: role, _value: text })),
        ),
    })),
    Match.option,
);
const controls = ({ _obj: owner, ...held }: typeof ActionObject.Type, path: typeof InterfaceDescription.Locator.Type): InterfaceDescription['containers'][number]['controls'] =>
    Array.flatMap(Record.toEntries(held), ([key, value]): InterfaceDescription['containers'][number]['controls'] => {
        const locator = Array.append(path, [owner, key] as const);
        return Option.match(leaf(value), {
            onSome: (stated) => [{ ...Struct.omit(stated, ['write']), locator, label: { text: key } }],
            onNone: () => (Schema.is(ActionObject)(value) ? controls(value, locator) : []),
        });
    });
const update = ({ _obj: owner, ...held }: typeof ActionObject.Type, [key, ...below]: Array.NonEmptyReadonlyArray<string>, to: unknown): Result.Result<unknown, Unmatched | Cause.IllegalArgumentError> => {
    const value = held[key];
    const unmatched = Result.fail(Unmatched.of({ subject: `option of ${owner}`, query: Option.some(key), candidates: Record.keys(held) }));
    return Array.match(below, {
        onEmpty: () =>
            Object.hasOwn(held, key)
                ? Result.fromOption(
                      Option.flatMap(leaf(value), ({ write }): Option.Option<unknown> => write(to)),
                      () => new Cause.IllegalArgumentError(`option ${key} of ${owner} takes a value of the kind it holds, received ${typeof to}`),
                  )
                : unmatched,
        onNonEmpty: (deeper) => (Schema.is(ActionObject)(value) ? Result.map(update(value, deeper, to), (inner) => ({ ...value, [Array.headNonEmpty(deeper)]: inner })) : unmatched),
    });
};
const toolbar = {
    current: Effect.map(Photoshop.activeTool, ({ key: id, title: label }) => ({ id, label })),
    select: (id: string) => Photoshop.modal(`tool ${id}`, () => Photoshop.play([{ _obj: 'select', _target: [{ _ref: id }] }])),
    changes: Stream.unwrap(Notifications.useSync(Struct.get('changes'))),
    options: {
        describe: (at: typeof InterfaceDescription.Locator.Type) => Effect.map(Photoshop.property(ToolOptions), ({ currentToolOptions }) => controls(currentToolOptions, at)),
        operate: (tool: string, path: Array.NonEmptyReadonlyArray<string>, to: unknown) =>
            Photoshop.property(ToolOptions).pipe(
                Effect.flatMap(({ currentToolOptions, currentToolOptions: { _obj: owner } }) => Effect.map(Effect.fromResult(update(currentToolOptions, path, to)), (value) => ({ _obj: owner, [Array.headNonEmpty(path)]: value }))),
                Effect.flatMap((options) => Photoshop.modal(`option ${path.join(' ')} of tool ${tool}`, () => Photoshop.play([{ _obj: 'set', _target: [{ _ref: tool }], to: options }]))),
            ),
    },
    pointer: Effect.map(Notifications.use(Struct.get('operations')), (operations) => ({ operations })),
    canvas,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { toolbar };
