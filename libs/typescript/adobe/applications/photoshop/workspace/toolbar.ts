import type { Action } from '@rasm/macos-automation/action';
import type { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { app, constants } from 'adobe:photoshop';
import { Array, Effect, flow, Formatter, Match, Option, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import type { SelectionType } from 'photoshop/dom/Constants';
import type { Document } from 'photoshop/dom/Document';
import type { Bounds } from 'photoshop/dom/objects/Bounds';
import { Notifications } from '#/notifications';
import { Photoshop } from '#/scripting/application';

// --- [TYPES] ---------------------------------------------------------------------------

interface Route {
    readonly member: string;
    readonly carries: (typeof Action.PointerInput.Type)['modifiers'];
    readonly draw: (drawn: { readonly document: Document; readonly points: Array.NonEmptyReadonlyArray<readonly [number, number]>; readonly mode: SelectionType; readonly bounds: Bounds }) => Promise<unknown>;
}

// --- [MODELS] --------------------------------------------------------------------------

class ActionObject extends Schema.Opaque<ActionObject>()(Schema.StructWithRest(Schema.Struct({ _obj: Schema.String }), [Schema.Record(Schema.String, Schema.Unknown)])) {}
const ToolOptions = Schema.Struct({ currentToolOptions: ActionObject });
const Enumerated = Schema.Struct({ _enum: Schema.String, _value: Schema.String });
const Unit = Schema.Struct({ _unit: Schema.String, _value: Schema.Finite });
const Rectangle = Schema.Struct({ left: Schema.Finite, top: Schema.Finite, right: Schema.Finite, bottom: Schema.Finite });
const decodeBounded = Schema.decodeUnknownEffect(Schema.declare((input: unknown): input is Bounds => Schema.is(Rectangle)(input)));
const View = Schema.Struct({
    viewInfo: Schema.Struct({ activeView: Schema.Struct({ globalBounds: Rectangle }) }),
    viewTransform: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const leaf = Match.type<unknown>().pipe(
    Match.withReturnType<Pick<InterfaceDescription['containers'][number]['controls'][number], 'kind' | 'value' | 'selected'> & { readonly write: (to: unknown) => Option.Option<unknown> }>(),
    Match.when(Match.boolean, (value) => ({ kind: 'toggle', value: { _tag: 'bool', value }, write: Option.liftPredicate(Predicate.isBoolean) })),
    Match.when(Match.number, (value) => ({ kind: 'number', value: { _tag: 'real', value }, write: Option.liftPredicate(Predicate.isNumber) })),
    Match.when(Match.string, (value) => ({ kind: 'text', value: { _tag: 'text', value }, write: Option.liftPredicate(Predicate.isString) })),
    Match.when(Schema.is(Unit), ({ _unit: role, _value: value }) => ({
        kind: 'measure',
        value: { _tag: 'real', value },
        write: flow(
            Option.liftPredicate(Predicate.isNumber),
            Option.map((number) => ({ _unit: role, _value: number })),
        ),
    })),
    Match.when(Schema.is(Enumerated), ({ _enum: role, _value: value }) => ({
        kind: 'choice',
        value: { _tag: 'text', value },
        selected: 'attribute',
        write: flow(
            Option.liftPredicate(Predicate.isString),
            Option.map((text) => ({ _enum: role, _value: text })),
        ),
    })),
    Match.option,
);
const isActionObject = Schema.is(ActionObject);
const controls = ({ _obj: owner, ...held }: ActionObject, path: typeof InterfaceDescription.LocatorPath.Type): InterfaceDescription['containers'][number]['controls'] =>
    Array.flatMap(Record.toEntries(held), ([key, value]): InterfaceDescription['containers'][number]['controls'] => {
        const locator = Array.append(path, [owner, key] as const);
        return Option.match(leaf(value), {
            onSome: (stated) => [{ ...Struct.omit(stated, ['write']), locator, label: { text: key } }],
            onNone: () => (isActionObject(value) ? controls(value, locator) : []),
        });
    });
const update = ({ _obj: owner, ...held }: ActionObject, [key, ...below]: Array.NonEmptyReadonlyArray<string>, to: unknown): Result.Result<unknown, SearchError | ObjectModelError> => {
    const value = held[key];
    const unmatched = Result.fail(SearchError.of({ subject: `option of ${owner}`, query: Option.some(key), candidates: Record.keys(held) }));
    return Array.match(below, {
        onEmpty: () =>
            Record.has(held, key)
                ? leaf(value).pipe(
                      Option.flatMap(({ write }): Option.Option<unknown> => write(to)),
                      Result.fromOption(() => ObjectModelError.invalid(`option ${key} of ${owner} holds ${Formatter.format(value)}, received ${typeof to}`)()),
                  )
                : unmatched,
        onNonEmpty: (deeper) => (isActionObject(value) ? Result.map(update(value, deeper, to), (inner) => ({ ...value, [Array.headNonEmpty(deeper)]: inner })) : unmatched),
    });
};
const painting = Schema.is(Schema.Enum(constants.ToolType));
const polygon: Route = {
    member: 'Selection.selectPolygon',
    carries: ['shift', 'option'],
    draw: ({ document, points, mode }) =>
        document.selection.selectPolygon(
            Array.map(points, ([x, y]) => ({ x, y })),
            mode,
        ),
};
const routes: Record.ReadonlyRecord<string, Route> = {
    marqueeRectTool: { member: 'Selection.selectRectangle', carries: ['shift', 'option'], draw: ({ document, mode, bounds }) => document.selection.selectRectangle(bounds, mode) },
    marqueeEllipTool: { member: 'Selection.selectEllipse', carries: ['shift', 'option'], draw: ({ document, mode, bounds }) => document.selection.selectEllipse(bounds, mode) },
    lassoTool: polygon,
    polySelTool: polygon,
    moveTool: {
        member: 'Layer.translate',
        carries: [],
        draw: ({ document, points }) => {
            const [x0, y0] = Array.headNonEmpty(points);
            const [x1, y1] = Array.lastNonEmpty(points);
            return Promise.all(document.activeLayers.map((layer) => layer.translate(x1 - x0, y1 - y0)));
        },
    },
};
const toolbar = {
    current: Effect.map(Photoshop.activeTool, ({ key, title }) => ({ id: key, label: title })),
    select: (id: string) => Photoshop.modal(`tool ${id}`, () => Photoshop.play([{ _obj: 'select', _target: [{ _ref: id }] }])),
    changes: Stream.unwrap(Notifications.useSync(Struct.get('changes'))),
    options: {
        describe: (at: typeof InterfaceDescription.LocatorPath.Type) => Effect.map(Photoshop.property(ToolOptions), ({ currentToolOptions }) => controls(currentToolOptions, at)),
        operate: Effect.fnUntraced(function* (tool: string, path: Array.NonEmptyReadonlyArray<string>, to: unknown) {
            const { currentToolOptions } = yield* Photoshop.property(ToolOptions);
            const options = { ...Struct.pick(currentToolOptions, ['_obj']), [Array.headNonEmpty(path)]: yield* Effect.fromResult(update(currentToolOptions, path, to)) };
            return yield* Photoshop.modal(`option ${path.join(' ')} of tool ${tool}`, () => Photoshop.play([{ _obj: 'set', _target: [{ _ref: tool }], to: options }]));
        }),
    },
    pointer: Effect.map(Notifications.use(Struct.get('operations')), (operations) => ({ operations })),
    canvas: {
        view: Photoshop.property(View, 'document').pipe(
            Effect.when(Effect.sync(() => Predicate.isNotNullish(app.activeDocument))),
            Effect.map(
                Option.map(
                    ({
                        viewInfo: {
                            activeView: {
                                globalBounds: { left, top, right, bottom },
                            },
                        },
                        viewTransform,
                    }) => ({
                        frame: [
                            [left, top],
                            [right - left, bottom - top],
                        ] as const,
                        transform: viewTransform,
                    }),
                ),
            ),
        ),
        apply: Effect.fnUntraced(function* ({ pointer, path = [], modifiers, hold, every, jitter }: typeof Action.PointerInput.Type) {
            const [{ classId, title }, document] = yield* Effect.all([Photoshop.activeTool, Effect.fromOption(Option.fromNullishOr(app.activeDocument), ObjectModelError.from({ _tag: 'Unavailable' }, 'active document'))]);
            const samples = Array.prepend(path, pointer);
            const points = Array.map(samples, ([x, y]): readonly [number, number] => [x, y]);
            const pressured = new Set(Array.map(samples, (sample) => sample[2])).size > 1;
            const mode = Match.value(modifiers).pipe(
                Match.when(
                    (held) => held.includes('shift') && held.includes('option'),
                    () => constants.SelectionType.INTERSECT,
                ),
                Match.when(
                    (held) => held.includes('shift'),
                    () => constants.SelectionType.EXTEND,
                ),
                Match.when(
                    (held) => held.includes('option'),
                    () => constants.SelectionType.DIMINISH,
                ),
                Match.orElse(() => constants.SelectionType.REPLACE),
            );
            const [x0, y0] = Array.headNonEmpty(points);
            const [x1, y1] = Array.lastNonEmpty(points);
            const drawn = { document, points, mode, bounds: yield* Effect.orDie(decodeBounded({ left: Math.min(x0, x1), top: Math.min(y0, y1), right: Math.max(x0, x1), bottom: Math.max(y0, y1) })) };
            const { member, carries, run } = yield* Effect.fromOption(
                Option.firstSomeOf([
                    Option.map(Option.liftPredicate(classId, painting), (tool): Pick<Route, 'member' | 'carries'> & { readonly run: Effect.Effect<void, ObjectModelError> } => ({
                        member: `PathItem.strokePath ${tool}`,
                        carries: [],
                        run: Effect.gen(function* () {
                            const names = new Set(Array.makeBy(document.pathItems.length, (index) => document.pathItems[index]?.name));
                            const name = yield* Array.findFirst(
                                Array.makeBy(names.size + 1, (index) => `${tool} ${index}`),
                                (each) => !names.has(each),
                            ).pipe(Effect.fromOption, Effect.orDie);
                            const refused = ObjectModelError.refused(`path ${name}`);
                            const added = yield* Effect.acquireRelease(
                                Effect.try({
                                    try: () =>
                                        document.pathItems.add(name, [
                                            Object.assign(new app.SubPathInfo(), {
                                                closed: false,
                                                operation: constants.ShapeOperation.SHAPEXOR,
                                                entireSubPath: Array.map(points, ([x, y]) => Object.assign(new app.PathPointInfo(), { anchor: [x, y], leftDirection: [x, y], rightDirection: [x, y], kind: constants.PointKind.CORNERPOINT })),
                                            }),
                                        ]),
                                    catch: refused,
                                }).pipe(Effect.andThen(Effect.try({ try: () => document.pathItems.getByName(name), catch: refused }))),
                                (item) => Effect.orDie(Effect.tryPromise({ try: () => item.remove(), catch: ObjectModelError.refused(`remove of path ${name}`) })),
                            );
                            yield* Effect.tryPromise({ try: () => added.strokePath(tool, pressured), catch: ObjectModelError.refused(`strokePath of path ${name} with ${tool}`) });
                        }).pipe(Effect.scoped),
                    })),
                    Option.map(Record.get(routes, classId), (route) => ({ ...Struct.pick(route, ['member', 'carries']), run: Effect.tryPromise({ try: () => route.draw(drawn), catch: ObjectModelError.refused(`${route.member} with ${classId}`) }) })),
                ]),
                () => SearchError.of({ subject: 'tool Photoshop draws through a member', query: Option.some(classId), candidates: [...Record.values(constants.ToolType), ...Record.keys(routes)] }),
            );
            yield* Photoshop.modal(title, (context) => Photoshop.history(title, context, run));
            return {
                member,
                approximated: [...(pressured ? ['pressure as a taper'] : []), ...(samples.some((sample) => sample[3] !== undefined) ? ['tilt'] : []), ...([hold, every, jitter].some(Predicate.isNotUndefined) ? ['timing'] : []), ...(modifiers.some((held) => !carries.includes(held)) ? ['modifiers'] : [])],
            };
        }),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { toolbar };
