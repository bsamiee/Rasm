import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { hostEvents } from '@rasm/object-model/host-events';
import { HostObject } from '@rasm/object-model/host-object';
import { preserveProperties } from '@rasm/object-model/preserve-properties';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Array, Context, Deferred, Effect, Exit, FiberHandle, FiberSet, Layer, Option, Predicate, Record, Ref, Schema, Stream, Struct, flow } from 'effect';
import type { action, app, constants, core } from 'photoshop';
import type { ColorSampler } from 'photoshop/dom/ColorSampler';
import type { ActionDescriptor, ActionReference, BatchPlayCommandOptions, ExecuteAsModalOptions, ExecutionContext } from 'photoshop/dom/CoreModules';
import type { Document } from 'photoshop/dom/Document';
import type { imaging } from 'photoshop/dom/ImagingModule';
import type { PNGSaveOptions } from 'photoshop/dom/objects/SaveOptions';

// --- [VALUES] --------------------------------------------------------------------------

const ACTIVE_ELEMENT = { _enum: 'ordinal', _value: 'targetEnum' } as const;
const DOCUMENT_EVENTS = ['open', 'save', 'close'];
const MODAL_EVENTS = ['toolModalStateChanged', 'modalStateChanged'];

// --- [TYPES] ---------------------------------------------------------------------------

interface ModalContext extends Pick<ExecutionContext, 'hostControl' | 'isCancelled'> {
    readonly reportProgress: (progress: { readonly value?: number; readonly commandName?: string }) => void;
}
interface ModalOptions extends Pick<ExecuteAsModalOptions, 'interactive' | 'timeOut'> {
    readonly openEdit?: 'commit' | 'cancel';
}
type PixelOptions = Omit<imaging.GetPixelsOptions, 'documentID' | 'layerID'>;
interface PhotoshopModule {
    readonly action: Omit<typeof action, 'recordAction'> & { readonly recordAction: (step: { readonly name: string; readonly methodName: string }, info: object) => Promise<void> };
    readonly app: typeof app;
    readonly constants: typeof constants;
    readonly core: Omit<typeof core, 'executeAsModal'> & { readonly executeAsModal: (target: (context: ModalContext) => Promise<unknown>, options: ExecuteAsModalOptions) => Promise<unknown> };
    readonly imaging: typeof imaging;
}

const Module = HostObject(Struct.Record(['action', 'app', 'constants', 'core', 'imaging'] satisfies readonly (keyof PhotoshopModule)[], Schema.Unknown), (module): module is PhotoshopModule => Predicate.isObject(module));
const idKey = { id: ({ id }: { readonly id: number }) => id };
const Tool = Schema.Struct({ id: Schema.String, label: Schema.String, classId: Schema.String }).pipe(Schema.encodeKeys({ id: 'key', label: 'title' }));
const ActiveView = Schema.Struct({ viewInfo: Schema.Struct({ activeView: Schema.Struct({ globalBounds: Schema.Struct(Struct.Record(['left', 'top', 'right', 'bottom'], Schema.Finite)) }) }), viewTransform: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]) });

class Photoshop extends Context.Service<Photoshop>()('@rasm/photoshop/application/Photoshop', {
    make: Effect.gen(function* () {
        const { action, app, constants, core, imaging } = yield* UxpHost.require('photoshop', Module);
        const openStates = yield* Ref.make<Record.ReadonlyRecord<string, string>>({});
        const notifications = yield* listenNotifications({ action, core }, [...DOCUMENT_EVENTS, 'select', ...MODAL_EVENTS]).pipe(
            Stream.tap(({ name, event }) => Option.match(MODAL_EVENTS.includes(name) ? decodeModalState(event) : Option.none(), { onNone: () => Effect.void, onSome: ({ level, kind, title = name }) => Ref.update(openStates, level > 0 ? Record.set(name, kind?.value ?? title) : Record.remove(name)) })),
            Stream.share({ capacity: 'unbounded' }),
        );
        yield* notifications.pipe(Stream.runDrain, Effect.tapCause(Effect.logError), Effect.forkScoped);
        const channel = Containment.kind({
            items: (document: Document) => document.channels,
            key: { name: ({ name, parent }) => (Array.countBy(parent.channels, (each) => each.name === name) === 1 ? name : undefined) },
            by: { name: (document, name) => document.channels.getByName(String(name)) },
            owner: Struct.get('parent'),
        });
        return {
            action,
            app,
            constants,
            core,
            imaging,
            notifications,
            modalOperations: Effect.map(Ref.get(openStates), Record.values),
            containment: new Containment(app, {
                document: Containment.kind({ items: (photoshop: PhotoshopModule['app']) => photoshop.documents, key: idKey }),
                textFont: Containment.kind({ items: (photoshop: PhotoshopModule['app']) => photoshop.fonts, key: { postScriptName: Struct.get('postScriptName') }, by: { postScriptName: (photoshop, name) => photoshop.fonts.getByName(String(name)) } }),
                layer: Containment.kind({ items: (owner: Document | Document['layers'][number]) => owner.layers, key: idKey, nested: true, owner: ({ document }) => document }),
                artboard: Containment.kind({ items: (document: Document) => document.artboards, key: idKey }),
                componentChannel: channel,
                alphaChannel: channel,
                colorSampler: Containment.kind({ items: (document: Document) => document.colorSamplers, owner: Struct.get<ColorSampler, 'parent'>('parent') }),
                countItem: Containment.kind({ items: (document: Document) => document.countItems, owner: ({ parent }) => parent.parent }),
                guide: Containment.kind({ items: (document: Document) => document.guides, key: idKey, owner: Struct.get('parent') }),
                historyState: Containment.kind({ items: (document: Document) => document.historyStates, key: idKey, owner: Struct.get('parent') }),
                layerComp: Containment.kind({ items: (document: Document) => document.layerComps, key: idKey, owner: Struct.get('parent') }),
                pathItem: Containment.kind({ items: (document: Document) => document.pathItems, key: idKey, owner: Struct.get('parent') }),
            }),
        };
    }),
}) {
    // --- [DESCRIPTORS]

    static readonly batchPlay = (commands: readonly ActionDescriptor[], options: BatchPlayCommandOptions = {}) =>
        Photoshop.use(({ action }) => Effect.tryPromise({ try: () => action.batchPlay([...commands], options), catch: ObjectModelError.refused(Array.map(commands, Struct.get('_obj')).join(', ')) })).pipe(
            Effect.tap((replies) => Effect.transposeOption(Array.findFirst(Array.zip(commands, replies), ([{ _obj: command }, reply]) => Option.map(decodeRefusal(reply), (refusal) => Effect.fail(ObjectModelError.refused(command)(refusal)))))),
        );
    static readonly readProperties = <const Fields extends Schema.Struct.Fields>(properties: Schema.Struct<Fields>, target: 'application' | 'document' | ActionReference = 'application') =>
        Photoshop.batchPlay(Array.map(Struct.keys(properties.fields), (_property) => ({ _obj: 'get', _target: [{ _property }, Predicate.isString(target) ? { _ref: target, ...ACTIVE_ELEMENT } : target] }))).pipe(Effect.flatMap((replies) => Schema.decodeUnknownEffect(properties)(Object.assign({}, ...replies))));
    static readonly multiGet = Effect.fnUntraced(function* <const Fields extends Schema.Struct.Fields>(properties: Schema.Struct<Fields>, kind: string, owner?: ActionReference) {
        const { app } = yield* Photoshop;
        const { backgroundLayer = null } = (owner === undefined ? app.activeDocument : app.documents.find(({ id }) => id === owner['_id'])) ?? {};
        const index = kind === 'layer' && backgroundLayer !== null ? 0 : 1;
        const replies = yield* Photoshop.batchPlay([{ _obj: 'multiGet', _target: owner ?? { _ref: 'document', ...ACTIVE_ELEMENT }, extendedReference: [Struct.keys(properties.fields), { _obj: kind, index, count: -1 }], options: { failOnMissingProperty: false, failOnMissingElement: false } }]);
        const [{ list }] = yield* Schema.decodeUnknownEffect(Schema.Tuple([Schema.Struct({ list: Schema.Array(properties) })]))(replies);
        return list;
    });
    static readonly bundle = Effect.map(Photoshop.readProperties(Schema.Struct({ hostName: Schema.NonEmptyString })), Struct.get('hostName'));

    // --- [EXECUTION]

    static readonly suppressDialogs = Photoshop.use(({ app, constants }) => preserveProperties(app, { displayDialogs: constants.DialogModes.ERROR }));
    static readonly executeAsModal = Effect.fnUntraced(function* <A, E, R>(label: string, body: (context: ModalContext) => Effect.Effect<A, E, R>, { openEdit, ...options }: ModalOptions = {}) {
        const [{ core }, services, outcome] = yield* Effect.all([Photoshop, Effect.context<R>(), Deferred.make<A, E | ObjectModelError>()]);
        const work = (context: ModalContext) =>
            Effect.raceFirst(
                awaitCancel(context, label),
                Effect.suspend(() => body(context)),
            ).pipe(Deferred.into(outcome), Effect.andThen(Deferred.await(outcome)), Effect.provideContext(services));
        yield* openEdit === undefined ? Effect.void : Effect.tryPromise({ try: () => core.endModalToolState(openEdit === 'commit'), catch: ObjectModelError.refused(`${openEdit} of the open edit`) });
        yield* FiberHandle.makeRuntimePromise().pipe(
            Effect.flatMap((run) => Effect.tryPromise({ try: () => core.executeAsModal((context) => run(work(context)), { ...options, commandName: label }), catch: rejectionOf(label) })),
            Effect.catch((error) => Deferred.fail(outcome, error)),
            Effect.scoped,
        );
        return yield* Deferred.await(outcome);
    });
    static readonly suspendHistory = <A, E, R>(label: string, { hostControl }: ModalContext, body: Effect.Effect<A, E, R>) =>
        Photoshop.use(({ action, app }) =>
            app.documents.reduce<Effect.Effect<A, E | ObjectModelError, R>>(
                (inner, { id }) =>
                    Effect.acquireUseRelease(
                        Effect.tryPromise({ try: () => hostControl.suspendHistory({ documentID: id, name: label }), catch: ObjectModelError.refused(`suspendHistory of document ${id}`) }),
                        () => inner,
                        (suspension, exit) =>
                            Effect.when(
                                Effect.tryPromise({ try: () => hostControl.resumeHistory(suspension, Exit.isSuccess(exit)), catch: ObjectModelError.refused(`resumeHistory of document ${id}`) }),
                                Effect.sync(() => action.validateReference({ _ref: 'document', _id: id })),
                            ),
                    ),
                body,
            ),
        );
    static readonly commit = <A, E, R>(label: string, body: Effect.Effect<A, E, R> | ((context: ModalContext) => Effect.Effect<A, E, R>), options?: ModalOptions) => Photoshop.executeAsModal(label, (context) => Photoshop.suspendHistory(label, context, Predicate.isFunction(body) ? body(context) : body), options);
    static readonly recordable = <A, I extends object, E, R>({ name, method, info, run }: { readonly name: string; readonly method: string; readonly info: Schema.Codec<A, I>; readonly run: (info: A) => Effect.Effect<A, E, R> }) => {
        const decode = Schema.decodeUnknownEffect(info);
        const perform = flow(run, Effect.flatMap(Schema.encodeEffect(info)));
        const install = Effect.flatMap(FiberSet.makeRuntimePromise<R>(), (play) => preserveProperties<object>(globalThis, { [method]: (_context: unknown, recorded: unknown) => play(Effect.flatMap(decode(recorded), perform)) }));
        const note = (performed: I) => Photoshop.use(({ action }) => Effect.tryPromise({ try: () => action.recordAction({ name, methodName: method }, performed), catch: ObjectModelError.refused(`recordAction ${name}`) }));
        return { layer: Layer.effectDiscard(install), run: flow(perform, Effect.flatMap(note)) };
    };
    static readonly execute = (code: string, label: string, options?: ModalOptions) =>
        Photoshop.commit(
            label,
            Photoshop.use(({ containment }) => containment.evaluate(code)),
            options,
        );

    // --- [IMAGES]

    static readonly #resolveLayerOrDocument = (target: Specifier) =>
        Photoshop.use(({ app, containment }) =>
            Effect.filterOrFail(
                containment.resolve(target),
                (object): object is Document | Document['layers'][number] => object instanceof app.Document || object instanceof app.Layer,
                () => SearchError.from({ _tag: 'Missing' }, 'document, layer, or artboard', { query: target.path })(),
            ),
        );
    static readonly render = Effect.fnUntraced(function* (target: Specifier, file: File, options: Partial<Pick<PNGSaveOptions, 'compression' | 'interlaced' | 'method'>> = {}) {
        const [{ app }, layerOrDocument] = yield* Effect.all([Photoshop, Photoshop.#resolveLayerOrDocument(target)]);
        return yield* Photoshop.executeAsModal(
            `Render ${target.leaf}`,
            Effect.fnUntraced(function* ({ hostControl }) {
                const document = layerOrDocument instanceof app.Layer ? layerOrDocument.document : layerOrDocument;
                const { registerAutoCloseDocument } = yield* Effect.mapError(decodeHostControl(hostControl), ObjectModelError.refused('registerAutoCloseDocument'));
                const copy = yield* Effect.tryPromise({ try: () => document.duplicate(), catch: ObjectModelError.refused(`duplicate of document ${document.id}`) });
                yield* Effect.tryPromise({ try: () => Promise.resolve(Reflect.apply(registerAutoCloseDocument, hostControl, [copy.id])), catch: ObjectModelError.refused(`registerAutoCloseDocument of document ${copy.id}`) }).pipe(
                    Effect.onError(() => Effect.orDie(Effect.try({ try: () => copy.closeWithoutSaving(), catch: ObjectModelError.refused(`closeWithoutSaving of document ${copy.id}`) }))),
                );
                yield* layerOrDocument instanceof app.Layer ? Effect.andThen(showOnly(copy.layers, layerPath(layerOrDocument)), Effect.tryPromise({ try: () => copy.crop(layerOrDocument.bounds), catch: ObjectModelError.refused(`crop to layer ${layerOrDocument.id}`) })) : Effect.void;
                const saving = yield* Effect.orDie(decodeSaveAs(copy.saveAs));
                yield* Effect.tryPromise({ try: () => Promise.resolve(saving.png(file, options, true)), catch: ObjectModelError.refused(`saveAs.png to ${file.nativePath}`) });
            }),
        );
    });
    static readonly #readImage = Effect.fnUntraced(function* <A>(target: Specifier, options: PixelOptions, read: (image: imaging.GetPixelsResult, host: PhotoshopModule['imaging']) => Promise<A>) {
        const [{ app, imaging: host }, layerOrDocument] = yield* Effect.all([Photoshop, Photoshop.#resolveLayerOrDocument(target)]);
        const source = layerOrDocument instanceof app.Layer ? { documentID: layerOrDocument.document.id, layerID: layerOrDocument.id } : { documentID: layerOrDocument.id };
        const refusal = ObjectModelError.refused(`pixels of ${target.leaf}`);
        return yield* Photoshop.executeAsModal(`Read pixels of ${target.leaf}`, () =>
            Effect.acquireUseRelease(
                Effect.tryPromise({ try: () => host.getPixels({ ...options, ...source }), catch: refusal }),
                (image) => Effect.tryPromise({ try: () => read(image, host), catch: refusal }),
                ({ imageData }) => Effect.orDie(Effect.tryPromise({ try: () => Promise.resolve(imageData.dispose()), catch: refusal })),
            ),
        );
    });
    static readonly getPixels = (target: Specifier, options: PixelOptions & imaging.GetDataOptions = {}) =>
        Photoshop.#readImage(target, Struct.omit(options, ['chunky', 'fullRange']), ({ imageData, sourceBounds, level }) => {
            const { width, height, components, pixelFormat, colorProfile } = imageData;
            return imageData.getData(Struct.pick(options, ['chunky', 'fullRange'])).then((data) => ({ data, width, height, components, pixelFormat, colorProfile, bounds: sourceBounds, level }));
        });
    static readonly encodeImageData = (target: Specifier, options: Omit<PixelOptions, 'applyAlpha' | 'colorSpace' | 'componentSize'> = {}) =>
        Photoshop.#readImage(target, { ...options, applyAlpha: true, colorSpace: 'RGB', componentSize: 8 }, ({ imageData }, host) => host.encodeImageData({ imageData })).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Schema.Uint8Array)));

    // --- [EVENTS]

    static readonly listen = (names: readonly string[], group?: 'OS' | 'UI') => Stream.unwrap(Photoshop.useSync((host) => listenNotifications(host, names, group)));
    static readonly events = Photoshop.useSync(({ notifications }) =>
        notifications.pipe(
            Stream.filter(({ name }) => DOCUMENT_EVENTS.includes(name)),
            Stream.map(({ name, event }) => ({ name, target: Option.map(decodeDocumentEvent(event), ({ documentID }) => Specifier.root.child('document' satisfies keyof Photoshop['Service']['containment']['kinds'], { id: documentID }).path), detail: Option.none() })),
        ),
    ).pipe(Stream.unwrap);

    // --- [TOOLS]

    static readonly activeTool = Photoshop.use(({ core }) => Effect.tryPromise({ try: () => core.getActiveTool(), catch: ObjectModelError.refused('active tool') })).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Tool)));
    static readonly selectTool = (id: string) => Photoshop.executeAsModal(`tool ${id}`, () => Effect.asVoid(Photoshop.batchPlay([{ _obj: 'select', _target: [{ _ref: id }] }])));
    static readonly viewport = Photoshop.readProperties(ActiveView, 'document').pipe(
        Effect.when(Photoshop.useSync(({ app }) => Predicate.isNotNullish(app.activeDocument))),
        Effect.map(
            Option.map(({ viewInfo, viewTransform }) => {
                const { left, top, right, bottom } = viewInfo.activeView.globalBounds;
                return {
                    frame: [
                        [left, top],
                        [right - left, bottom - top],
                    ] as const,
                    transform: viewTransform,
                };
            }),
        ),
    );

    // --- [LAYER]

    static readonly layer = UxpApplication.layer({ bundle: Photoshop.bundle, execute: Photoshop.execute, render: Photoshop.render, events: Photoshop.events, suppressDialogs: Photoshop.suppressDialogs }).pipe(Layer.provideMerge(Layer.effect(Photoshop, Photoshop.make)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRejection = Schema.decodeUnknownOption(Schema.Struct({ _tag: Schema.Literals([2, 9]).transform(['Cancelled', 'Unavailable']) }).pipe(Schema.encodeKeys({ _tag: 'number' })));
const decodeRefusal = Schema.decodeUnknownOption(Schema.Struct({ _obj: Schema.Literal('error'), message: Schema.String, result: Schema.Int }));
const decodeDocumentEvent = Schema.decodeUnknownOption(Schema.Struct({ documentID: Schema.Int }));
const decodeModalState = Schema.decodeUnknownOption(Schema.Struct({ level: Schema.Int, kind: Schema.optionalKey(Schema.Struct({ value: Schema.String }).pipe(Schema.encodeKeys({ value: '_value' }))), title: Schema.optionalKey(Schema.String) }));
const decodeHostControl = Schema.decodeUnknownEffect(Schema.Struct({ registerAutoCloseDocument: HostObject.Callable }));
const decodeSaveAs = Schema.decodeUnknownEffect(HostObject({ png: HostObject.Callable }));

const listenNotifications = ({ action, core }: Pick<PhotoshopModule, 'action' | 'core'>, names: readonly string[], group?: 'OS' | 'UI') =>
    hostEvents<readonly [name: string, event: unknown]>(`notifications ${names.join(', ')}`, {
        add: (listener) => (group === undefined ? action.addNotificationListener([...names], listener) : core.addNotificationListener(group, [...names], listener)),
        remove: (listener) => (group === undefined ? action.removeNotificationListener([...names], listener) : core.removeNotificationListener(group, [...names], listener)),
    }).pipe(Stream.map(([name, event]) => ({ name, event })));
const rejectionOf = (label: string) => (cause: unknown) =>
    ObjectModelError.from(
        Option.getOrElse(decodeRejection(cause), () => ({ _tag: 'Refused' as const })),
        label,
    )(cause);
const awaitCancel = (context: ModalContext, label: string) =>
    Effect.callback<never, ObjectModelError>((resume) => {
        Object.assign(context, { onCancel: () => resume(ObjectModelError.from({ _tag: 'Cancelled' }, label)()) });
        return Effect.sync(() => Object.assign(context, { onCancel: undefined }));
    });
const layerPath = (layer: Document['layers'][number] | null): readonly number[] => (layer === null ? [] : [layer.id, ...layerPath(layer.parent)]);
const showOnly = (layers: readonly Document['layers'][number][], path: readonly number[]): Effect.Effect<void, ObjectModelError> =>
    Effect.forEach(
        layers,
        (layer) => {
            const visible = path.includes(layer.id);
            const setVisible = Effect.try({ try: () => Object.assign(layer, { visible }), catch: ObjectModelError.refused(`visible of layer ${layer.id}`) });
            return visible && layer.id !== path[0] ? Effect.andThen(setVisible, showOnly(layer.layers ?? [], path)) : setVisible;
        },
        { discard: true },
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Photoshop };
