import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { preserveProperties } from '@rasm/object-model/preserve-properties';
import type { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Context, type Duration, Effect, flow, Layer, Option, Predicate, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const HostClass = HostObject({ name: Schema.NonEmptyString }, (value): value is abstract new () => object => Predicate.isFunction(value));
const IdKey = Schema.Struct({ id: Schema.Int });
const Project = HostObject({ items: HostObject.Collection, itemByID: HostObject.Callable, layerByID: HostObject.Callable, toolType: Schema.mutableKey(Schema.Finite) });
const Composition = HostObject({ ...IdKey.fields, layers: HostObject.Collection, time: Schema.Finite, resolutionFactor: Schema.Tuple([Schema.Int, Schema.Int]), saveFrameToPng: HostObject.Callable });
const Application = HostObject({ project: Project, ...Struct.Record(['beginSuppressDialogs', 'endSuppressDialogs', 'beginUndoGroup', 'endUndoGroup'], HostObject.Callable) });
const Templated = { templates: Schema.Array(Schema.String), applyTemplate: HostObject.Callable };
const RenderQueueItem = HostObject({ ...Templated, ...Struct.Record(['skipFrames', 'status', 'timeSpanDuration', 'timeSpanStart'], Schema.Finite), ...Struct.Record(['outputModule', 'remove'], HostObject.Callable), render: Schema.Boolean });
const RenderQueue = HostObject({ ...Struct.Record(['item', 'queueInAME', 'renderAsync', 'stopRendering'], HostObject.Callable), items: HostObject({ add: HostObject.Callable }), numItems: Schema.Int, rendering: Schema.Boolean, lastError: Schema.String });
const RenderModule = HostObject({ app: HostObject({ project: HostObject({ renderQueue: RenderQueue }) }), RQItemStatus: HostObject(Struct.Record(['DONE', 'ERR_STOPPED', 'USER_STOPPED'], Schema.Finite)) });
const Module = Schema.Struct({ app: Application, CompItem: HostClass, FolderItem: HostClass, FootageItem: HostClass, ToolType: Schema.Record(Schema.String, Schema.Finite) });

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
                    is: Schema.is(HostObject(IdKey.fields, (item): item is object => item instanceof CompItem || item instanceof FolderItem || item instanceof FootageItem))<object>,
                    owner: () => app.project,
                }),
                layer: Containment.kind({
                    items: ({ layers }: typeof Composition.Type) => layers,
                    base: 1,
                    key: { id: Struct.get('id') },
                    by: { id: (composition, id) => Option.getOrUndefined(Option.liftPredicate(app.project.layerByID(id), (layer) => isLayer(layer) && layer.containingComp.id === composition.id)) },
                    is: isLayer<object>,
                    owner: ({ containingComp }) => containingComp,
                }),
            }),
        };
    }),
}) {
    // --- [EXECUTION]

    static readonly suppressDialogs = AfterEffects.use(({ app }) => {
        const refusal = ObjectModelError.refused('dialog suppression');
        return Effect.acquireRelease(Effect.try({ try: () => app.beginSuppressDialogs(), catch: refusal }), () => Effect.orDie(Effect.try({ try: () => app.endSuppressDialogs(false), catch: refusal })));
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
    static readonly resolveComposition = Effect.fnUntraced(function* (target: Specifier) {
        const { containment, CompItem } = yield* AfterEffects;
        return yield* Effect.mapError(decodeComposition(yield* containment.resolve(target)), SearchError.from({ _tag: 'Missing' }, CompItem.name, { query: target.path }));
    });
    static readonly render = Effect.fnUntraced(function* (target: Specifier, { nativePath }: Pick<File, 'nativePath'>, { time, resolutionFactor = [1, 1] }: Partial<Pick<typeof Composition.Type, 'time' | 'resolutionFactor'>> = {}) {
        const composition = yield* AfterEffects.resolveComposition(target);
        const refusal = ObjectModelError.refused(`saveFrameToPng to ${nativePath}`);
        yield* preserveProperties(composition, { resolutionFactor });
        const deferred = yield* Effect.try({ try: (): unknown => composition.saveFrameToPng(time ?? composition.time, nativePath), catch: refusal }).pipe(Effect.flatMap((value) => Effect.mapError(decodeDeferred(value), refusal)));
        yield* Effect.try({ try: () => deferred.wait(), catch: refusal });
    }, Effect.scoped);
    static readonly exportComposition = Effect.fnUntraced(
        function* (
            target: Specifier,
            { nativePath }: Pick<File, 'nativePath'>,
            {
                renderSettings,
                outputModule,
                queueInAME,
                pollInterval = '100 millis',
                ...frames
            }: Partial<Pick<typeof RenderQueueItem.Type, 'skipFrames' | 'timeSpanDuration' | 'timeSpanStart'>> & {
                readonly renderSettings?: string | undefined;
                readonly outputModule?: string | undefined;
                readonly queueInAME?: { readonly start: boolean } | undefined;
                readonly pollInterval?: Duration.Input | undefined;
            } = {},
        ) {
            const composition = yield* AfterEffects.resolveComposition(target);
            const { app, RQItemStatus } = yield* UxpHost.require('aftereffects', RenderModule);
            const { renderQueue } = app.project;
            const subject = `export of ${target.path} to ${nativePath}`;
            const refusal = ObjectModelError.refused(subject);
            const call = <A>(member: () => A) =>
                Effect.try({ try: member, catch: refusal }).pipe(
                    Effect.filterOrFail(
                        (answer) => answer !== false,
                        () => refusal(),
                    ),
                );
            yield* renderQueue.rendering ? ObjectModelError.unavailable('render queue, while it renders')() : Effect.void;
            const queued = yield* call(() => Array.from({ length: renderQueue.numItems }, (_, index) => renderQueue.item(index + 1))).pipe(Effect.flatMap(decodeQueueItems));
            yield* Effect.forEach(
                queued.filter(({ render }) => render),
                (other) => preserveProperties(other, { render: false }),
            );
            const item = yield* Effect.acquireRelease(call(() => renderQueue.items.add(composition)).pipe(Effect.flatMap(decodeQueueItem)), (added) => Effect.orDie(call(() => added.remove())));
            const output = yield* call(() => item.outputModule(1)).pipe(Effect.flatMap(decodeOutputModule));
            const templates = [
                { owner: item, kind: 'render settings template', name: renderSettings },
                { owner: output, kind: 'output module template', name: outputModule },
            ];
            yield* Effect.forEach(templates, ({ owner, kind, name }) => (name === undefined ? Effect.void : lookup(owner.templates, { subject: kind, name, names: (template) => [template] }).pipe(Effect.flatMap((template) => call(() => owner.applyTemplate(template))))));
            yield* call(() => [Object.assign(item, frames), Object.assign(output, { file: nativePath })]);
            const outcomes = new Map<number, Effect.Effect<void, ObjectModelError>>([
                [RQItemStatus.DONE, Effect.void],
                [RQItemStatus.ERR_STOPPED, Effect.failSync(() => refusal(renderQueue.lastError))],
                [RQItemStatus.USER_STOPPED, Effect.failSync(ObjectModelError.from({ _tag: 'Cancelled' }, subject))],
            ]);
            const awaitStop = Effect.repeat(Effect.sleep(pollInterval), { while: () => renderQueue.rendering });
            const awaitEnd = awaitStop.pipe(
                Effect.map(() => outcomes.get(item.status)),
                Effect.repeat({ until: (outcome) => outcome !== undefined }),
                Effect.flatten,
            );
            const stop = Effect.orDie(call(() => renderQueue.stopRendering())).pipe(Effect.andThen(awaitStop), Effect.when(Effect.sync(() => renderQueue.rendering)));
            yield* queueInAME === undefined
                ? Effect.acquireRelease(
                      call(() => renderQueue.renderAsync(false)),
                      () => stop,
                  ).pipe(Effect.andThen(awaitEnd))
                : call(() => renderQueue.queueInAME(queueInAME.start));
        },
        flow(
            Effect.catchTag('SchemaError', (cause) => ObjectModelError.refused('render queue')(cause)),
            Effect.scoped,
        ),
    );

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
            Effect.flatMap(lookup(Record.toEntries(ToolType), { subject: 'tool type', name: id, names: ([name]) => [name] }), ([name, toolType]) => Effect.try({ try: () => Object.assign(project, { toolType } satisfies Partial<typeof project>), catch: ObjectModelError.refused(`tool type ${name}`) })),
        ).pipe(Effect.asVoid);

    // --- [LAYER]

    static readonly layer = UxpApplication.layer({ execute: AfterEffects.execute, render: AfterEffects.render, suppressDialogs: AfterEffects.suppressDialogs }).pipe(Layer.provideMerge(Layer.effect(AfterEffects, AfterEffects.make)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeComposition = Schema.decodeUnknownEffect(Composition);
const decodeDeferred = Schema.decodeUnknownEffect(HostObject({ wait: HostObject.Callable }));
const decodeOutputModule = Schema.decodeUnknownEffect(HostObject(Templated));
const decodeQueueItem = Schema.decodeUnknownEffect(RenderQueueItem);
const decodeQueueItems = Schema.decodeUnknownEffect(Schema.Array(RenderQueueItem));
const isLayer = Schema.is(Schema.Struct({ ...IdKey.fields, containingComp: IdKey }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffects };
