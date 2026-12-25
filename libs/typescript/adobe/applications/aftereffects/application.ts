import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { preserve } from '@rasm/object-model/preserve';
import type { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Context, Effect, Layer, Option, Predicate, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Class = HostObject({ name: Schema.NonEmptyString }, (value): value is abstract new () => object => Predicate.isFunction(value));
const Identified = Schema.Struct({ id: Schema.Int });
const Project = HostObject({ items: HostObject.Collection, itemByID: HostObject.Callable, layerByID: HostObject.Callable, toolType: Schema.mutableKey(Schema.Finite) });
const Composition = HostObject({ ...Identified.fields, layers: HostObject.Collection, time: Schema.Finite, resolutionFactor: Schema.Tuple([Schema.Int, Schema.Int]), saveFrameToPng: HostObject.Callable });
const Application = HostObject({ project: Project, beginSuppressDialogs: HostObject.Callable, endSuppressDialogs: HostObject.Callable, beginUndoGroup: HostObject.Callable, endUndoGroup: HostObject.Callable });
const Module = Schema.Struct({ app: Application, CompItem: Class, FolderItem: Class, FootageItem: Class, ToolType: Schema.Record(Schema.String, Schema.Finite) });

class AfterEffects extends Context.Service<AfterEffects>()('@rasm/aftereffects/application/AfterEffects', {
    make: Effect.map(UxpHost.require('aftereffects', Module), (module) => {
        const { app, CompItem, FolderItem, FootageItem } = module;
        return {
            ...module,
            containment: new Containment(app, {
                project: Containment.kind({ property: ({ project }: typeof Application.Type) => project }),
                item: Containment.kind({
                    items: ({ items }: typeof Project.Type) => items,
                    base: 1,
                    key: { id: Struct.get('id') },
                    by: { id: (project, id) => project.itemByID(id) },
                    is: Schema.is(HostObject(Identified.fields, (item): item is object => item instanceof CompItem || item instanceof FolderItem || item instanceof FootageItem))<object>,
                    owner: () => app.project,
                }),
                layer: Containment.kind({
                    items: ({ layers }: typeof Composition.Type) => layers,
                    base: 1,
                    key: { id: Struct.get('id') },
                    by: { id: (composition, id) => Option.getOrUndefined(Option.liftPredicate(app.project.layerByID(id), (layer) => isPlaced(layer) && layer.containingComp.id === composition.id)) },
                    is: Schema.is(Schema.Struct({ ...Identified.fields, containingComp: Schema.instanceOf(CompItem) }))<object>,
                    owner: ({ containingComp }) => containingComp,
                }),
            }),
        };
    }),
}) {
    // --- [EXECUTION]

    static readonly suppressDialogs = AfterEffects.use(({ app }) => {
        const refused = ObjectModelError.refused('dialog suppression');
        return Effect.acquireRelease(Effect.try({ try: () => app.beginSuppressDialogs(), catch: refused }), () => Effect.orDie(Effect.try({ try: () => app.endSuppressDialogs(false), catch: refused })));
    });
    static readonly commit = <A, E, R>(label: string, body: Effect.Effect<A, E, R>) =>
        AfterEffects.use(({ app }) =>
            UxpApplication.commit(
                label,
                (run) => {
                    app.beginUndoGroup(label);
                    try {
                        run();
                    } finally {
                        app.endUndoGroup();
                    }
                },
                body,
            ),
        );
    static readonly execute = (code: string, label: string) => AfterEffects.use(({ containment }) => containment.evaluate(code, { step: (call) => AfterEffects.commit(label, call) }));
    static readonly render = Effect.fnUntraced(function* (target: Specifier, { nativePath }: Pick<File, 'nativePath'>, { time, resolutionFactor = [1, 1] }: Partial<Pick<typeof Composition.Type, 'time' | 'resolutionFactor'>> = {}) {
        const { containment, CompItem } = yield* AfterEffects;
        const composition = yield* Effect.flatMap(containment.resolve(target), (found) => Effect.mapError(decodeComposition(found), SearchError.from({ _tag: 'Missing' }, CompItem.name, { query: target.path })));
        const refused = ObjectModelError.refused(`saveFrameToPng to ${nativePath}`);
        yield* preserve(composition, { resolutionFactor });
        const deferred = yield* Effect.try({ try: (): unknown => composition.saveFrameToPng(time ?? composition.time, nativePath), catch: refused }).pipe(Effect.flatMap((value) => Effect.mapError(decodeDeferred(value), refused)));
        yield* Effect.try({ try: () => deferred.wait(), catch: refused });
    }, Effect.scoped);

    // --- [TOOLS]

    static readonly activeTool = AfterEffects.use(({ app: { project }, ToolType }) =>
        Effect.fromOption(
            Record.findFirst(ToolType, (type) => type === project.toolType),
            SearchError.from({ _tag: 'Missing' }, 'tool type', { query: `${project.toolType}`, candidates: Record.keys(ToolType) }),
        ),
    ).pipe(Effect.map(([id]) => ({ id, label: id })));
    static readonly tools = AfterEffects.useSync(({ ToolType }) => Record.collect(ToolType, (id) => ({ id, label: id })));
    static readonly selectTool = (id: string) =>
        AfterEffects.use(({ app: { project }, ToolType }) =>
            Effect.fromOption(Record.get(ToolType, id), SearchError.from({ _tag: 'Missing' }, 'tool type', { query: id, candidates: Record.keys(ToolType) })).pipe(
                Effect.flatMap((toolType) => Effect.try({ try: () => Object.assign(project, { toolType } satisfies Partial<typeof project>), catch: ObjectModelError.refused(`tool type ${id}`) })),
                Effect.asVoid,
            ),
        );

    // --- [LAYER]

    static readonly layer = UxpApplication.layer({ execute: AfterEffects.execute, render: AfterEffects.render, suppressDialogs: AfterEffects.suppressDialogs }).pipe(Layer.provideMerge(Layer.effect(AfterEffects, AfterEffects.make)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeComposition = Schema.decodeUnknownEffect(Composition);
const decodeDeferred = Schema.decodeUnknownEffect(HostObject({ wait: HostObject.Callable }));
const isPlaced = Schema.is(Schema.Struct({ containingComp: Identified }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffects };
