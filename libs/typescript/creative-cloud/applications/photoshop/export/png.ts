import { Unmatched } from '@rasm/search/unmatched';
import { HostError } from '@rasm/object-model/host-object';
import { Specifier } from '@rasm/object-model/specifier';
import { UxpHost } from '@rasm/uxp/plugin';
import type { Render } from '@rasm/uxp/requests';
import { app } from 'adobe:photoshop';
import type { File } from 'adobe:uxp';
import { Effect, Option, Predicate, Result, Schema } from 'effect';
import type { Document } from 'photoshop/dom/Document';
import { Photoshop } from '#/scripting/application';

// --- [MODELS] --------------------------------------------------------------------------

const Exportable = Schema.declare((input: unknown) => input instanceof app.Document || input instanceof app.Layer);
const Stored = Schema.declare((input: unknown): input is globalThis.File => Schema.is(UxpHost.Entry)(input));
const Closing = Schema.Struct({ registerAutoCloseDocument: Schema.declare((input: unknown): input is (documentID: number) => Promise<void> => Predicate.isFunction(input)) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const lineage = (layer: Document['layers'][number] | null): readonly number[] => (layer === null ? [] : [layer.id, ...lineage(layer.parent)]);
const isolate = (layers: readonly Document['layers'][number][], id: number, above: readonly number[]): Effect.Effect<void, HostError> =>
    Effect.forEach(
        layers.filter((layer) => layer.id !== id),
        (layer) => (above.includes(layer.id) ? isolate(layer.layers ?? [], id, above) : Effect.try({ try: () => Object.assign(layer, { visible: false }), catch: HostError.refused(`visible of layer ${layer.id}`) })),
        { discard: true },
    );
const render = Effect.fnUntraced(function* ({ target, label }: Render, file: File) {
    const { containment } = yield* Photoshop;
    const [found, stored] = yield* Effect.all([Specifier.locate(containment, target).pipe(Effect.filterOrFail(Schema.is(Exportable), () => Unmatched.of({ subject: 'document, layer, or artboard', query: Option.some(target.path) }))), Effect.orDie(Schema.decodeUnknownEffect(Stored)(file))]);
    return yield* Photoshop.modal(
        label,
        Effect.fnUntraced(function* ({ hostControl }) {
            const { document, placed } = found instanceof app.Layer ? { document: found.document, placed: [found] } : { document: found, placed: [] };
            const closing = yield* Effect.fromResult(Result.liftPredicate(hostControl, Schema.is(Closing), HostError.refused('registerAutoCloseDocument of the modal scope, which this Photoshop lacks')));
            const copy = yield* Effect.tryPromise({ try: () => document.duplicate(), catch: HostError.refused(`duplicate of document ${document.id}`) });
            yield* Effect.tryPromise({ try: () => closing.registerAutoCloseDocument(copy.id), catch: HostError.refused(`registerAutoCloseDocument of document ${copy.id}`) }).pipe(
                Effect.onError(() => Effect.orDie(Effect.try({ try: () => copy.closeWithoutSaving(), catch: HostError.refused(`closeWithoutSaving of document ${copy.id}`) }))),
            );
            yield* Effect.forEach(placed, ({ id, bounds, parent }) => Effect.andThen(isolate(copy.layers, id, lineage(parent)), Effect.tryPromise({ try: () => copy.crop(bounds), catch: HostError.refused(`crop to ${bounds.left} ${bounds.top} ${bounds.right} ${bounds.bottom}`) })), { discard: true });
            yield* Effect.tryPromise({ try: () => copy.saveAs.png(stored, undefined, true), catch: HostError.refused(`saveAs.png to ${file.nativePath}`) });
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { render };
