import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { listen } from '@rasm/object-model/listen';
import { preserve } from '@rasm/object-model/preserve';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpHost } from '@rasm/uxp/host';
import { action, app, constants, core } from 'adobe:photoshop';
import type { File } from 'adobe:uxp';
import { Array, Context, Deferred, Effect, Exit, Option, Predicate, Record, Ref, Schema, Stream, Struct } from 'effect';
import type { ColorSampler } from 'photoshop/dom/ColorSampler';
import type { ActionDescriptor, BatchPlayCommandOptions, ExecutionContext } from 'photoshop/dom/CoreModules';
import type { Document } from 'photoshop/dom/Document';

// --- [VALUES] --------------------------------------------------------------------------

const DOCUMENT_EVENTS = ['open', 'save', 'close'];
const MODAL_EVENTS = ['toolModalStateChanged', 'modalStateChanged'];

// --- [TYPES] ---------------------------------------------------------------------------

const Identified = Schema.Struct({ id: Schema.Int });

class Photoshop extends Context.Service<Photoshop>()('@rasm/photoshop/application/Photoshop', {
    make: Effect.gen(function* () {
        const held = yield* Ref.make<Record.ReadonlyRecord<string, string>>({});
        const notices = yield* notifications([...DOCUMENT_EVENTS, 'select', ...MODAL_EVENTS]).pipe(
            Stream.tap(([name, descriptor]) =>
                decodeModalState(descriptor).pipe(
                    Option.filter(() => MODAL_EVENTS.includes(name)),
                    Option.flatMap(({ level, kind, title }) => Option.map(Option.fromUndefinedOr(kind?.value ?? title), (operation) => held.pipe(Ref.update(level > 0 ? Record.set(name, operation) : Record.remove(name))))),
                    Effect.transposeOption,
                ),
            ),
            Stream.share({ capacity: 'unbounded' }),
        );
        yield* notices.pipe(Stream.runDrain, Effect.tapCause(Effect.logError), Effect.forkScoped);
        const channel = Containment.kind({ items: (document: Document) => document.channels, key: { fields: { name: Schema.String } }, by: { name: (document, name) => document.channels.getByName(String(name)) }, owner: Struct.get('parent') });
        return {
            notices,
            operations: held.pipe(Ref.get, Effect.map(Record.values)),
            containment: new Containment(app, {
                document: Containment.kind({ items: (photoshop: typeof app) => photoshop.documents, key: Identified }),
                textFont: Containment.kind({ items: (photoshop: typeof app) => photoshop.fonts, key: { fields: { postScriptName: Schema.String } }, by: { postScriptName: (photoshop, name) => photoshop.fonts.getByName(String(name)) } }),
                layer: Containment.kind({ items: (owner: Document | Document['layers'][number]) => owner.layers, key: Identified, nested: true, owner: ({ document }) => document }),
                artboard: Containment.kind({ items: (document: Document) => document.artboards, key: Identified }),
                componentChannel: channel,
                alphaChannel: channel,
                colorSampler: Containment.kind({ items: (document: Document) => document.colorSamplers, owner: Struct.get<ColorSampler, 'parent'>('parent') }),
                countItem: Containment.kind({ items: (document: Document) => document.countItems, owner: ({ parent }) => parent.parent }),
                guide: Containment.kind({ items: (document: Document) => document.guides, key: Identified, owner: Struct.get('parent') }),
                historyState: Containment.kind({ items: (document: Document) => document.historyStates, key: Identified, owner: Struct.get('parent') }),
                layerComp: Containment.kind({ items: (document: Document) => document.layerComps, key: Identified, owner: Struct.get('parent') }),
                pathItem: Containment.kind({ items: (document: Document) => document.pathItems, key: Identified, owner: Struct.get('parent') }),
            }),
        };
    }),
}) {
    // --- [DESCRIPTORS]

    static readonly play = (commands: ActionDescriptor[], options: BatchPlayCommandOptions = {}) =>
        Effect.tryPromise({ try: () => action.batchPlay(commands, options), catch: ObjectModelError.refused(Array.map(commands, Struct.get('_obj')).join(', ')) }).pipe(
            Effect.tap((replies) => Effect.transposeOption(Array.findFirst(Array.zip(commands, replies), ([{ _obj: command }, reply]) => Option.map(decodeRefusal(reply), (refusal) => Effect.fail(ObjectModelError.refused(command)(refusal)))))),
        );
    static readonly property = <const Fields extends Schema.Struct.Fields>(reply: Schema.Struct<Fields>, _ref: 'application' | 'document' = 'application') =>
        Photoshop.play(Array.map(Struct.keys(reply.fields), (_property) => ({ _obj: 'get', _target: [{ _property }, { _ref, _enum: 'ordinal', _value: 'targetEnum' }] }))).pipe(Effect.flatMap((replies) => Schema.decodeUnknownEffect(reply)(Object.assign({}, ...replies))));
    static readonly application = Effect.map(Photoshop.property(Schema.Struct({ hostName: Schema.NonEmptyString })), Struct.get('hostName'));
    static readonly activeTool = Effect.tryPromise({ try: () => core.getActiveTool(), catch: ObjectModelError.refused('active tool') }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Schema.Struct(Struct.Record(['key', 'title', 'classId'], Schema.String)))));

    // --- [EXECUTION]

    static readonly suppressDialogs = preserve(app, { displayDialogs: constants.DialogModes.ERROR });
    static readonly #cancelled = (context: ExecutionContext) =>
        Effect.callback<never>((resume) => {
            Object.assign(context, { onCancel: () => resume(Effect.interrupt) });
            return Effect.sync(() => Object.assign(context, { onCancel: undefined }));
        });
    static readonly modal = Effect.fnUntraced(function* <A, E, R>(commandName: string, body: (context: ExecutionContext) => Effect.Effect<A, E, R>, options: Omit<Parameters<typeof core.executeAsModal>[1], 'commandName'> = {}) {
        const [services, outcome] = yield* Effect.all([Effect.context<R>(), Deferred.make<A, E | ObjectModelError>()]);
        yield* Effect.tryPromise({
            try: (signal) =>
                core.executeAsModal(
                    (context) =>
                        Effect.raceFirst(
                            Photoshop.#cancelled(context),
                            Effect.suspend(() => body(context)),
                        ).pipe(Deferred.into(outcome), (work) => Effect.runPromiseWith(services)(work, { signal })),
                    { ...options, commandName },
                ),
            catch: (cause) => Option.match(decodeRejected(cause), { onNone: () => ObjectModelError.refused(commandName), onSome: (reason) => ObjectModelError.from(reason, commandName) })(cause),
        }).pipe(Effect.catch((error) => Deferred.fail(outcome, error)));
        return yield* Deferred.await(outcome);
    });
    static readonly history = <A, E, R>(label: string, { hostControl }: ExecutionContext, body: Effect.Effect<A, E, R>) =>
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
        );
    static readonly commit = <A, E, R>(label: string, body: Effect.Effect<A, E, R>) => Photoshop.modal(label, (context) => Photoshop.history(label, context, body));
    static readonly execute = (code: string, label: string) =>
        Photoshop.commit(
            label,
            Photoshop.use(({ containment }) => containment.evaluate(code)),
        );
    static readonly render = Effect.fnUntraced(function* (target: Specifier, file: File, options?: Parameters<Document['saveAs']['png']>[1]) {
        const { containment } = yield* Photoshop;
        const [found, stored] = yield* Effect.all([Effect.filterOrFail(containment.resolve(target), isExportable, () => SearchError.from({ _tag: 'Missing' }, 'document, layer, or artboard', { query: target.path })()), Effect.orDie(decodeStored(file))]);
        return yield* Photoshop.modal(
            `Render ${target.leaf}`,
            Effect.fnUntraced(function* ({ hostControl }) {
                const document = found instanceof app.Layer ? found.document : found;
                const closing = yield* Effect.fromOption(Option.liftPredicate(hostControl, isClosing), ObjectModelError.refused('registerAutoCloseDocument'));
                const copy = yield* Effect.tryPromise({ try: () => document.duplicate(), catch: ObjectModelError.refused(`duplicate of document ${document.id}`) });
                yield* Effect.tryPromise({ try: () => closing.registerAutoCloseDocument(copy.id), catch: ObjectModelError.refused(`registerAutoCloseDocument of document ${copy.id}`) }).pipe(
                    Effect.onError(() => Effect.orDie(Effect.try({ try: () => copy.closeWithoutSaving(), catch: ObjectModelError.refused(`closeWithoutSaving of document ${copy.id}`) }))),
                );
                yield* found instanceof app.Layer ? Effect.andThen(isolate(copy.layers, found.id, lineage(found.parent)), Effect.tryPromise({ try: () => copy.crop(found.bounds), catch: ObjectModelError.refused(`crop to layer ${found.id}`) })) : Effect.void;
                yield* Effect.tryPromise({ try: () => copy.saveAs.png(stored, options, true), catch: ObjectModelError.refused(`saveAs.png to ${file.nativePath}`) });
            }),
        );
    });

    // --- [EVENTS]

    static readonly listen = (names: readonly string[]) => notifications(names);
    static readonly events = Photoshop.useSync(({ notices }) =>
        notices.pipe(
            Stream.filter(([name]) => DOCUMENT_EVENTS.includes(name)),
            Stream.map(([name, descriptor]) => ({
                name,
                target: Option.map(decodeDocumentEvent(descriptor), ({ documentID }) => Specifier.make({ steps: [{ separator: '/', kind: 'document' satisfies keyof Photoshop['Service']['containment']['kinds'], selector: Specifier.Selector.cases.Key.make({ key: 'id', value: documentID }) }] }).path),
                detail: Option.none(),
            })),
        ),
    ).pipe(Stream.unwrap);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRejected = Schema.decodeUnknownOption(Schema.Struct({ _tag: Schema.Literals([2, 9]).transform(['Cancelled', 'Unavailable']) }).pipe(Schema.encodeKeys({ _tag: 'number' })));
const decodeRefusal = Schema.decodeUnknownOption(Schema.Struct({ _obj: Schema.Literal('error'), message: Schema.String, result: Schema.Int }));
const decodeDocumentEvent = Schema.decodeUnknownOption(Schema.Struct({ documentID: Schema.Int }));
const decodeModalState = Schema.decodeUnknownOption(Schema.Struct({ level: Schema.Int, kind: Schema.optionalKey(Schema.Struct({ _enum: Schema.String, value: Schema.String }).pipe(Schema.encodeKeys({ value: '_value' }))), title: Schema.optionalKey(Schema.String) }));
const decodeStored = Schema.decodeUnknownEffect(Schema.declare((input): input is globalThis.File => Schema.is(UxpHost.Entry)(input)));
const isExportable = Schema.is(Schema.declare((input) => input instanceof app.Document || input instanceof app.Layer));
const isClosing = Schema.is(Schema.Struct({ registerAutoCloseDocument: Schema.declare((input): input is (documentID: number) => Promise<void> => Predicate.isFunction(input)) }));

const notifications = (names: readonly string[]) => listen<readonly [name: string, descriptor: unknown]>(`notifications ${names.join(', ')}`, { add: (listener) => action.addNotificationListener([...names], listener), remove: (listener) => action.removeNotificationListener([...names], listener) });
const lineage = (layer: Document['layers'][number] | null): readonly number[] => (layer === null ? [] : [layer.id, ...lineage(layer.parent)]);
const isolate = (layers: readonly Document['layers'][number][], id: number, above: readonly number[]): Effect.Effect<void, ObjectModelError> =>
    Effect.forEach(
        layers.filter((layer) => layer.id !== id),
        (layer) => (above.includes(layer.id) ? isolate(layer.layers ?? [], id, above) : Effect.try({ try: () => Object.assign(layer, { visible: false }), catch: ObjectModelError.refused(`visible of layer ${layer.id}`) })),
        { discard: true },
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Photoshop };
