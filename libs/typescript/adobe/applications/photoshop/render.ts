import { ObjectModelError } from '@rasm/object-model/errors';
import type { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpHost } from '@rasm/uxp/host';
import { app } from 'adobe:photoshop';
import type { File } from 'adobe:uxp';
import { Effect, Option, Predicate, Schema } from 'effect';
import type { Document } from 'photoshop/dom/Document';
import { Photoshop } from '#/scripting/application';

// --- [MODELS] --------------------------------------------------------------------------

const isExportable = Schema.is(Schema.declare((input: unknown) => input instanceof app.Document || input instanceof app.Layer));
const decodeStored = Schema.decodeUnknownEffect(Schema.declare((input: unknown): input is globalThis.File => Schema.is(UxpHost.Entry)(input)));
const isClosing = Schema.is(Schema.Struct({ registerAutoCloseDocument: Schema.declare((input: unknown): input is (documentID: number) => Promise<void> => Predicate.isFunction(input)) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const lineage = (layer: Document['layers'][number] | null): readonly number[] => (layer === null ? [] : [layer.id, ...lineage(layer.parent)]);
const isolate = (layers: readonly Document['layers'][number][], id: number, above: readonly number[]): Effect.Effect<void, ObjectModelError> =>
    Effect.forEach(
        layers.filter((layer) => layer.id !== id),
        (layer) => (above.includes(layer.id) ? isolate(layer.layers ?? [], id, above) : Effect.try({ try: () => Object.assign(layer, { visible: false }), catch: ObjectModelError.refused(`visible of layer ${layer.id}`) })),
        { discard: true },
    );
const render = Effect.fnUntraced(function* (target: Specifier, file: File) {
    const { containment } = yield* Photoshop;
    const [found, stored] = yield* Effect.all([containment.resolve(target).pipe(Effect.filterOrFail(isExportable, () => SearchError.of({ subject: 'document, layer, or artboard', query: Option.some(target.path) }))), Effect.orDie(decodeStored(file))]);
    return yield* Photoshop.modal(
        `Render ${target.leaf}`,
        Effect.fnUntraced(function* ({ hostControl }) {
            const { document, placed } = found instanceof app.Layer ? { document: found.document, placed: [found] } : { document: found, placed: [] };
            const closing = yield* Effect.fromOption(Option.liftPredicate(hostControl, isClosing), () => ObjectModelError.refused('registerAutoCloseDocument')());
            const copy = yield* Effect.tryPromise({ try: () => document.duplicate(), catch: ObjectModelError.refused(`duplicate of document ${document.id}`) });
            yield* Effect.tryPromise({ try: () => closing.registerAutoCloseDocument(copy.id), catch: ObjectModelError.refused(`registerAutoCloseDocument of document ${copy.id}`) }).pipe(
                Effect.onError(() => Effect.orDie(Effect.try({ try: () => copy.closeWithoutSaving(), catch: ObjectModelError.refused(`closeWithoutSaving of document ${copy.id}`) }))),
            );
            yield* Effect.forEach(placed, ({ id, bounds, parent }) => Effect.andThen(isolate(copy.layers, id, lineage(parent)), Effect.tryPromise({ try: () => copy.crop(bounds), catch: ObjectModelError.refused(`crop to ${bounds.left} ${bounds.top} ${bounds.right} ${bounds.bottom}`) })), { discard: true });
            yield* Effect.tryPromise({ try: () => copy.saveAs.png(stored, undefined, true), catch: ObjectModelError.refused(`saveAs.png to ${file.nativePath}`) });
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { render };
