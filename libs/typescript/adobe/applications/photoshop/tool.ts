import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { Array, Data, Effect, Formatter, identity, Match, Option, pipe, Record, Result, Schema, Struct } from 'effect';
import type { SelectionType } from 'photoshop/dom/Constants';
import type { Document } from 'photoshop/dom/Document';
import type { Bounds } from 'photoshop/dom/objects/Bounds';
import { Photoshop } from '#/application';

// --- [TYPES] ---------------------------------------------------------------------------

type Value = boolean | number | string;
type Path = Array.NonEmptyReadonlyArray<string>;
type Point = readonly [x: number, y: number, pressure?: number];
interface Drawing {
    readonly document: Document;
    readonly points: Array.NonEmptyReadonlyArray<Point>;
    readonly mode: SelectionType;
    readonly bounds: Bounds;
    readonly simulatePressure: boolean;
    readonly feather: number | undefined;
    readonly antiAlias: boolean | undefined;
}
interface DrawingMethod {
    readonly member: string;
    readonly takes: { readonly modifiers: boolean; readonly soft: boolean };
    readonly draw: (drawing: Drawing) => Effect.Effect<unknown, ObjectModelError>;
}

const Descriptor = Schema.StructWithRest(Schema.Struct({ _obj: Schema.String }), [Schema.Record(Schema.String, Schema.Unknown)]);
const ToolOptions = Schema.Struct({ currentToolOptions: Descriptor });

class PhotoshopTool extends Data.Class<Effect.Success<typeof Photoshop.activeTool>> {
    static readonly active = Effect.map(Photoshop.activeTool, (tool) => new PhotoshopTool(tool));

    options() {
        return Effect.map(this.#readOptions(), (descriptor) => listOptions(descriptor, []));
    }
    set(path: Path, value: Value) {
        const { id } = this;
        return this.#readOptions().pipe(
            Effect.flatMap((descriptor) => Effect.fromResult(replaceOption(descriptor, path, value))),
            Effect.flatMap((descriptor) => Photoshop.executeAsModal(`option ${path.join(' ')} of tool ${id}`, () => Photoshop.batchPlay([{ _obj: 'set', _target: [{ _ref: id }], to: Struct.pick(descriptor, ['_obj', Array.headNonEmpty(path)]) }]))),
            Effect.asVoid,
        );
    }
    draw({ points, modifiers = [], feather, antiAlias }: { readonly points: Array.NonEmptyReadonlyArray<Point>; readonly modifiers?: readonly ('option' | 'shift')[] | undefined; readonly feather?: number | undefined; readonly antiAlias?: boolean | undefined }) {
        const { classId, label } = this;
        return Effect.gen(function* () {
            const host = yield* Photoshop;
            const document = yield* Effect.fromOption(Option.fromNullishOr(host.app.activeDocument), ObjectModelError.unavailable('active document'));
            const methods = drawingMethods(host);
            const { member, takes, draw } = yield* Effect.fromOption(Record.get(methods, classId), SearchError.from({ _tag: 'Missing' }, 'tool Photoshop draws through a member', { query: classId, candidates: Record.keys(methods) }));
            const { SelectionType: modes } = host.constants;
            const simulatePressure = new Set(Array.map(points, (point) => point[2])).size > 1;
            const mode = Match.value({ shift: modifiers.includes('shift'), option: modifiers.includes('option') }).pipe(
                Match.when({ shift: true, option: true }, () => modes.INTERSECT),
                Match.when({ shift: true }, () => modes.EXTEND),
                Match.when({ option: true }, () => modes.DIMINISH),
                Match.orElse(() => modes.REPLACE),
            );
            const [[x0, y0], [x1, y1]] = [Array.headNonEmpty(points), Array.lastNonEmpty(points)];
            const bounds = yield* Effect.orDie(decodeBounds({ left: Math.min(x0, x1), top: Math.min(y0, y1), right: Math.max(x0, x1), bottom: Math.max(y0, y1) }));
            yield* Photoshop.commit(label, draw({ document, points, mode, bounds, simulatePressure, feather, antiAlias }));
            const approximated = { 'pressure as a taper': simulatePressure, modifiers: !takes.modifiers && modifiers.length > 0, 'feather of the tool': takes.soft && feather === undefined, 'smoothing of the tool': takes.soft && antiAlias === undefined };
            return { member, approximated: Struct.keys(approximated).filter((aspect) => approximated[aspect]) };
        });
    }

    #readOptions() {
        const { id } = this;
        return Effect.zip(Photoshop.activeTool, Photoshop.readProperties(ToolOptions)).pipe(
            Effect.filterOrFail(
                ([active]) => active.id === id,
                ([active]) => SearchError.from({ _tag: 'Missing' }, 'active tool', { query: id, candidates: [active.id] })(),
            ),
            Effect.map(([, { currentToolOptions }]) => currentToolOptions),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPTIONS]

const isDescriptor = Schema.is(Descriptor);
const readOption = Match.type<unknown>().pipe(
    Match.withReturnType<{ readonly kind: 'choice' | 'measure' | 'number' | 'text' | 'toggle'; readonly value: Value; readonly encode: (to: Value) => unknown }>(),
    Match.when(Match.boolean, (value) => ({ kind: 'toggle', value, encode: identity })),
    Match.when(Match.number, (value) => ({ kind: 'number', value, encode: identity })),
    Match.when(Match.string, (value) => ({ kind: 'text', value, encode: identity })),
    Match.when(Schema.is(Schema.Struct({ _unit: Schema.String, _value: Schema.Finite })), ({ _unit, _value: value }) => ({ kind: 'measure', value, encode: (_value) => ({ _unit, _value }) })),
    Match.when(Schema.is(Schema.Struct({ _enum: Schema.String, _value: Schema.String })), ({ _enum, _value: value }) => ({ kind: 'choice', value, encode: (_value) => ({ _enum, _value }) })),
    Match.option,
);
const listOptions = (descriptor: typeof Descriptor.Type, parentPath: readonly string[]): readonly { readonly path: Path; readonly kind: 'choice' | 'measure' | 'number' | 'text' | 'toggle'; readonly value: Value }[] =>
    Record.toEntries(Struct.omit(descriptor, ['_obj'])).flatMap(([key, value]) => {
        const path = Array.append(parentPath, key);
        return Option.match(readOption(value), { onSome: ({ kind, value: option }) => [{ path, kind, value: option }], onNone: () => (isDescriptor(value) ? listOptions(value, path) : []) });
    });
const replaceOption = (descriptor: typeof Descriptor.Type, [key, ...rest]: Path, to: Value): Result.Result<typeof Descriptor.Type, SearchError | ObjectModelError> => {
    const { _obj: owner, ...options } = descriptor;
    const value = options[key];
    const unmatched = Result.fail(SearchError.from({ _tag: 'Missing' }, `option of ${owner}`, { query: key, candidates: Record.keys(options) })());
    return Array.match(rest, {
        onEmpty: () =>
            Record.has(options, key)
                ? readOption(value).pipe(
                      Option.filter((option) => typeof option.value === typeof to),
                      Option.map(({ encode }) => ({ ...descriptor, [key]: encode(to) })),
                      Result.fromOption(() => ObjectModelError.invalid(`option ${key} of ${owner} holds ${Formatter.format(value)}, received ${typeof to}`)()),
                  )
                : unmatched,
        onNonEmpty: (path) => (isDescriptor(value) ? Result.map(replaceOption(value, path, to), (inner) => ({ ...descriptor, [key]: inner })) : unmatched),
    });
};

// --- [STROKES]

const decodeBounds = Schema.decodeUnknownEffect(Schema.declare((input: unknown): input is Bounds => Schema.is(Schema.Struct(Struct.Record(['left', 'top', 'right', 'bottom'], Schema.Finite)))(input)));
const drawWith = (member: string, takes: DrawingMethod['takes'], draw: (drawing: Drawing) => Promise<unknown>): DrawingMethod => ({ member, takes, draw: (drawing) => Effect.tryPromise({ try: () => draw(drawing), catch: ObjectModelError.refused(member) }) });
const selectSoft = (member: 'selectRectangle' | 'selectEllipse' | 'selectPolygon', draw: (drawing: Drawing) => Promise<unknown>) => drawWith(`Selection.${member}`, { modifiers: true, soft: true }, draw);
const selectLine = (member: 'selectRow' | 'selectColumn', draw: (drawing: Drawing) => Promise<unknown>) => drawWith(`Selection.${member}`, { modifiers: true, soft: false }, draw);
const drawingMethods = ({ app, constants }: Pick<Photoshop['Service'], 'app' | 'constants'>): Record.ReadonlyRecord<string, DrawingMethod> => {
    const polygon = selectSoft('selectPolygon', ({ document, points, mode, feather, antiAlias }) =>
        document.selection.selectPolygon(
            Array.map(points, ([x, y]) => ({ x, y })),
            mode,
            feather,
            antiAlias,
        ),
    );
    const stroke = (tool: (typeof constants)['ToolType'][keyof (typeof constants)['ToolType']]): DrawingMethod => ({
        member: `PathItem.strokePath ${tool}`,
        takes: { modifiers: false, soft: false },
        draw: Effect.fnUntraced(function* ({ document, points, simulatePressure }) {
            const names = new Set(Array.makeBy(document.pathItems.length, (index) => document.pathItems[index]?.name));
            const name = yield* pipe(
                Array.makeBy(names.size + 1, (index) => `${tool} ${index}`),
                Array.findFirst((each) => !names.has(each)),
                Effect.fromOption,
                Effect.orDie,
            );
            const refused = ObjectModelError.refused(`path ${name}`);
            const path = yield* Effect.acquireRelease(
                Effect.try({
                    try: () => {
                        const entireSubPath = Array.map(points, ([x, y]) => Object.assign(new app.PathPointInfo(), { ...Struct.Record(['anchor', 'leftDirection', 'rightDirection'], [x, y]), kind: constants.PointKind.CORNERPOINT }));
                        document.pathItems.add(name, [Object.assign(new app.SubPathInfo(), { closed: false, operation: constants.ShapeOperation.SHAPEXOR, entireSubPath })]);
                        return document.pathItems.getByName(name);
                    },
                    catch: refused,
                }),
                (item) => Effect.orDie(Effect.tryPromise({ try: () => item.remove(), catch: refused })),
            );
            yield* Effect.tryPromise({ try: () => path.strokePath(tool, simulatePressure), catch: ObjectModelError.refused(`strokePath of path ${name} with ${tool}`) });
        }, Effect.scoped),
    });
    return {
        marqueeRectTool: selectSoft('selectRectangle', ({ document, mode, bounds, feather, antiAlias }) => document.selection.selectRectangle(bounds, mode, feather, antiAlias)),
        marqueeEllipTool: selectSoft('selectEllipse', ({ document, mode, bounds, feather, antiAlias }) => document.selection.selectEllipse(bounds, mode, feather, antiAlias)),
        marqueeSingleRowTool: selectLine('selectRow', ({ document, mode, points }) => document.selection.selectRow(Array.lastNonEmpty(points)[1], mode)),
        marqueeSingleColumnTool: selectLine('selectColumn', ({ document, mode, points }) => document.selection.selectColumn(Array.lastNonEmpty(points)[0], mode)),
        lassoTool: polygon,
        polySelTool: polygon,
        moveTool: drawWith('Layer.translate', { modifiers: false, soft: false }, ({ document, points }) => {
            const [[x0, y0], [x1, y1]] = [Array.headNonEmpty(points), Array.lastNonEmpty(points)];
            return Promise.all(document.activeLayers.map((layer) => layer.translate(x1 - x0, y1 - y0)));
        }),
        ...Record.fromIterableWith(Record.values(constants.ToolType), (tool) => [tool, stroke(tool)] as const),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PhotoshopTool };
