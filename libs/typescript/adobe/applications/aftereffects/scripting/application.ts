import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { UxpHost } from '@rasm/uxp/host';
import { Array, Context, Effect, Layer, Option, Predicate, Record, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Class = HostObject({ name: Schema.NonEmptyString }, (value): value is abstract new () => object => Predicate.isFunction(value));
const Identified = Schema.Struct({ id: Schema.Int });
const isPlaced = Schema.is(Schema.Struct({ containingComp: Identified }));
const Project = HostObject({ items: UxpHost.Collection, itemByID: HostObject.Callable, layerByID: HostObject.Callable, toolType: Schema.mutableKey(Schema.Finite) });
const Composition = HostObject({ ...Identified.fields, layers: UxpHost.Collection });
const Application = HostObject({ project: Project, beginSuppressDialogs: HostObject.Callable, endSuppressDialogs: HostObject.Callable, beginUndoGroup: HostObject.Callable, endUndoGroup: HostObject.Callable });
const Module = Schema.Struct({
    app: Application,
    CompItem: Class,
    FolderItem: Class,
    FootageItem: Class,
    ToolType: Schema.Record(Schema.String, Schema.Finite),
});

// --- [SERVICES] ------------------------------------------------------------------------

class AfterEffects extends Context.Service<AfterEffects>()('@rasm/aftereffects/scripting/application/AfterEffects', {
    make: Effect.map(UxpHost.require('aftereffects', Module), ({ app, CompItem, FolderItem, FootageItem, ToolType }) => ({
        app,
        CompItem,
        ToolType,
        tools: new Map(Array.map(Record.toEntries(ToolType), ([id, toolType]) => [toolType, { id, label: id }] as const)),
        containment: new Containment(app, {
            project: Containment.kind({ property: ({ project }: typeof Application.Type) => project }),
            item: Containment.kind({
                items: ({ items }: typeof Project.Type) => items,
                base: 1,
                key: Identified,
                by: { id: (project, id) => project.itemByID(id) },
                is: Schema.is(HostObject(Identified.fields, (item): item is object => item instanceof CompItem || item instanceof FolderItem || item instanceof FootageItem))<object>,
                owner: () => app.project,
            }),
            layer: Containment.kind({
                items: ({ layers }: typeof Composition.Type) => layers,
                base: 1,
                key: Identified,
                by: { id: (composition, id) => Option.getOrUndefined(Option.liftPredicate(app.project.layerByID(id), (layer) => isPlaced(layer) && layer.containingComp.id === composition.id)) },
                is: Schema.is(Schema.Struct({ ...Identified.fields, containingComp: Schema.instanceOf(CompItem) }))<object>,
                owner: ({ containingComp }) => containingComp,
            }),
        }),
    })),
}) {
    static readonly #bracket = (subject: string, { begin, end }: Record.ReadonlyRecord<'begin' | 'end', (app: typeof Application.Type) => unknown>) =>
        AfterEffects.use(({ app }) => Effect.acquireRelease(Effect.try({ try: () => begin(app), catch: ObjectModelError.refused(subject) }), () => Effect.orDie(Effect.try({ try: () => end(app), catch: ObjectModelError.refused(subject) }))));
    static readonly suppressDialogs = AfterEffects.#bracket('dialog suppression', { begin: (app) => app.beginSuppressDialogs(), end: (app) => app.endSuppressDialogs(false) });
    static readonly execute = (code: string, label: string) => AfterEffects.use(({ containment }) => UxpHost.execute(containment, code, (call) => AfterEffects.#bracket(`undo group ${label}`, { begin: (app) => app.beginUndoGroup(label), end: (app) => app.endUndoGroup() }).pipe(Effect.andThen(call), Effect.scoped)));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const afterEffectsLayer = Layer.effect(AfterEffects, AfterEffects.make);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffects, afterEffectsLayer };
