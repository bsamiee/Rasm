import type { Action } from '@rasm/macos-automation/action';
import { HostError } from '@rasm/object-model/host-object';
import { Unmatched } from '@rasm/search/unmatched';
import { app, constants } from 'adobe:photoshop';
import { Array, Effect, Match, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { SelectionType, ToolType } from 'photoshop/dom/Constants';
import type { Document } from 'photoshop/dom/Document';
import type { Bounds } from 'photoshop/dom/objects/Bounds';
import { Photoshop } from '#/scripting/application';

// --- [TYPES] ---------------------------------------------------------------------------

interface Route {
    readonly member: string;
    readonly carries: (typeof Action.Input.Type)['modifiers'];
    readonly draw: (drawn: { readonly document: Document; readonly points: Array.NonEmptyReadonlyArray<readonly [number, number]>; readonly mode: SelectionType; readonly bounds: Bounds }) => Promise<unknown>;
}

// --- [MODELS] --------------------------------------------------------------------------

const Rectangle = Schema.Struct({ left: Schema.Finite, top: Schema.Finite, right: Schema.Finite, bottom: Schema.Finite });
const Bounded = Schema.declare((input: unknown): input is Bounds => Schema.is(Rectangle)(input));
const View = Schema.Struct({
    viewInfo: Schema.Struct({ activeView: Schema.Struct({ globalBounds: Rectangle }) }),
    viewTransform: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const painting = Schema.is(Schema.Enum(constants.ToolType));
const corner = ([x, y]: readonly [number, number]) => Object.assign(new app.PathPointInfo(), { anchor: [x, y], leftDirection: [x, y], rightDirection: [x, y], kind: constants.PointKind.CORNERPOINT });
const span = (points: Array.NonEmptyReadonlyArray<readonly [number, number]>) => {
    const [[x0, y0], [x1, y1]] = [Array.headNonEmpty(points), Array.lastNonEmpty(points)];
    return { left: Math.min(x0, x1), top: Math.min(y0, y1), right: Math.max(x0, x1), bottom: Math.max(y0, y1) };
};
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
            const [[x0, y0], [x1, y1]] = [Array.headNonEmpty(points), Array.lastNonEmpty(points)];
            return Promise.all(document.activeLayers.map((layer) => layer.translate(x1 - x0, y1 - y0)));
        },
    },
};
const stroke = Effect.fnUntraced(function* (document: Document, tool: ToolType, points: Array.NonEmptyReadonlyArray<readonly [number, number]>, pressured: boolean) {
    const names = new Set(Array.makeBy(document.pathItems.length, (index) => document.pathItems[index]?.name));
    const name = yield* Array.findFirst(
        Array.makeBy(names.size + 1, (index) => `${tool} ${index}`),
        (each) => !names.has(each),
    ).pipe(Effect.fromOption, Effect.orDie);
    const refused = HostError.refused(`path ${name}`);
    const added = yield* Effect.acquireRelease(
        Effect.try({ try: () => document.pathItems.add(name, [Object.assign(new app.SubPathInfo(), { closed: false, operation: constants.ShapeOperation.SHAPEXOR, entireSubPath: Array.map(points, corner) })]), catch: refused }).pipe(
            Effect.andThen(Effect.try({ try: () => document.pathItems.getByName(name), catch: refused })),
        ),
        (path) => Effect.orDie(Effect.tryPromise({ try: () => path.remove(), catch: HostError.refused(`remove of path ${name}`) })),
    );
    yield* Effect.tryPromise({ try: () => added.strokePath(tool, pressured), catch: HostError.refused(`strokePath of path ${name} with ${tool}`) });
}, Effect.scoped);
const canvas = {
    view: Effect.sync(() => Option.fromNullishOr(app.activeDocument)).pipe(
        Effect.flatMap((document) => Effect.transposeOption(Option.map(document, () => Photoshop.property(View, 'document')))),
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
    apply: Effect.fnUntraced(function* ({ pointer, path = [], modifiers, hold, every, jitter }: typeof Action.Input.Type) {
        const [{ classId, title }, document] = yield* Effect.all([Photoshop.activeTool, Effect.fromOption(Option.fromNullishOr(app.activeDocument), HostError.of({ _tag: 'Unavailable' }, 'active document'))]);
        const samples = Array.prepend(path, pointer);
        const points = Array.map(samples, ([x, y]): readonly [number, number] => [x, y]);
        const pressured = new Set(Array.map(samples, (sample) => sample[2])).size > 1;
        const mode = Match.value({ shift: modifiers.includes('shift'), option: modifiers.includes('option') }).pipe(
            Match.when({ shift: true, option: true }, () => constants.SelectionType.INTERSECT),
            Match.when({ shift: true }, () => constants.SelectionType.EXTEND),
            Match.when({ option: true }, () => constants.SelectionType.DIMINISH),
            Match.orElse(() => constants.SelectionType.REPLACE),
        );
        const drawn = { document, points, mode, bounds: yield* Effect.orDie(Schema.decodeUnknownEffect(Bounded)(span(points))) };
        const { member, carries, run } = yield* Effect.fromOption(
            Option.orElse(
                Option.map(Option.liftPredicate(classId, painting), (tool): Pick<Route, 'member' | 'carries'> & { readonly run: Effect.Effect<void, HostError> } => ({ member: `PathItem.strokePath ${tool}`, carries: [], run: stroke(document, tool, points, pressured) })),
                () => Option.map(Record.get(routes, classId), (route) => ({ ...Struct.pick(route, ['member', 'carries']), run: Effect.tryPromise({ try: () => route.draw(drawn), catch: HostError.refused(`${route.member} with ${classId}`) }) })),
            ),
            () => Unmatched.of({ subject: 'tool Photoshop draws through a member', query: Option.some(classId), candidates: [...Object.values(constants.ToolType), ...Record.keys(routes)] }),
        );
        yield* Photoshop.modal(title, (context) => Photoshop.history(title, context, run));
        return {
            member,
            approximated: [...(pressured ? ['pressure as a taper'] : []), ...(samples.some((sample) => sample[3] !== undefined) ? ['tilt'] : []), ...([hold, every, jitter].some(Predicate.isNotUndefined) ? ['timing'] : []), ...(modifiers.some((held) => !carries.includes(held)) ? ['modifiers'] : [])],
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { canvas };
