import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { preserve } from '@rasm/object-model/preserve';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Array, Context, Effect, Layer, Path, Predicate, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Application = HostObject({ name: Schema.NonEmptyString, path: Schema.NonEmptyString, userInteractionLevel: Schema.String, documents: HostObject.Collection, getSelectedToolName: HostObject.Callable, selectTool: HostObject.Callable });
const DocumentKey = Schema.Struct({ fullName: Schema.Unknown });
const Document = HostObject({ ...DocumentKey.fields, ...Struct.Record(['artboards', 'layers', 'pageItems'], HostObject.Collection), getPageItemFromUuid: HostObject.Callable, imageCapture: HostObject.Callable });
const Identified = Schema.Struct({ uuid: Schema.String });
const Rect = Schema.Struct({ bounds: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]) });
const Globals = Schema.Struct({ UserInteractionLevel: Schema.Struct({ DONTDISPLAYALERTS: Schema.String }), ImageCaptureOptions: Schema.declare((value): value is new (options: { readonly resolution: number; readonly transparency: boolean; readonly antiAliasing: boolean }) => object => Predicate.isFunction(value)) });

class Illustrator extends Context.Service<Illustrator>()('@rasm/illustrator/application/Illustrator', {
    make: Effect.map(Effect.all([UxpHost.require('illustrator', Schema.Struct({ app: Application })), Effect.suspend(() => decodeGlobals(globalThis))]), ([{ app }, globals]) => ({
        ...globals,
        app,
        containment: new Containment(app, {
            document: Containment.kind({ items: ({ documents }: typeof Application.Type) => documents, key: DocumentKey, is: Schema.is(Document)<object> }),
            artboard: Containment.kind({ items: ({ artboards }: typeof Document.Type) => artboards }),
            layer: Containment.kind({ items: ({ layers }: typeof Document.Type) => layers }),
            pageItem: Containment.kind({
                items: ({ pageItems }: typeof Document.Type) => pageItems,
                key: Identified,
                by: { uuid: (document, uuid) => document.getPageItemFromUuid(uuid) },
                is: Schema.is(Identified.mapFields(Struct.assign({ parentDocument: Schema.Unknown })))<object>,
                owner: ({ parentDocument }) => parentDocument,
            }),
        }),
    })),
}) {
    static readonly bundle = Illustrator.use(({ app }) => Path.Path.use((path) => path.toFileUrl(`${app.path}/${app.name}.app/`)));

    // --- [EXECUTION]

    static readonly suppressDialogs = Illustrator.use(({ app, UserInteractionLevel }) => preserve(app, { userInteractionLevel: UserInteractionLevel.DONTDISPLAYALERTS }));
    static readonly execute = (code: string) => Illustrator.use(({ containment }) => containment.evaluate(code));
    static readonly render = Effect.fnUntraced(function* (target: Specifier, file: File, { resolution = 72, transparency = true, antiAliasing = true }: Partial<ConstructorParameters<(typeof Globals.Type)['ImageCaptureOptions']>[0]> = {}) {
        const { containment, ImageCaptureOptions } = yield* Illustrator;
        const [found, first] = yield* Effect.all([containment.resolve(target), containment.resolve(Specifier.make({ steps: Array.take(target.steps, 1) }))]);
        const [document, { bounds }] = yield* Effect.mapError(Effect.all([decodeDocument(first), decodeRect(found)]), SearchError.from({ _tag: 'Missing' }, 'document, artboard, or page item', { query: target.path }));
        yield* Effect.try({ try: () => document.imageCapture(file, bounds, new ImageCaptureOptions({ resolution, transparency, antiAliasing })), catch: ObjectModelError.refused(`imageCapture of ${bounds.join(' ')} to ${file.nativePath}`) });
    });

    // --- [TOOLS]

    static readonly activeTool = Illustrator.use(({ app }) => Effect.try({ try: (): unknown => app.getSelectedToolName(), catch: ObjectModelError.refused('selected tool') })).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(Schema.NonEmptyString)),
        Effect.map((id) => ({ id, label: id })),
    );
    static readonly selectTool = (id: string) => Illustrator.use(({ app }) => Effect.asVoid(Effect.try({ try: (): unknown => app.selectTool(id), catch: ObjectModelError.refused(`tool ${id}`) })));

    // --- [LAYER]

    static readonly layer = UxpApplication.layer({ bundle: Illustrator.bundle, execute: Illustrator.execute, render: Illustrator.render, suppressDialogs: Illustrator.suppressDialogs }).pipe(Layer.provideMerge(Layer.effect(Illustrator, Illustrator.make)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeGlobals = Schema.decodeUnknownEffect(Globals);
const decodeDocument = Schema.decodeUnknownEffect(Document);
const decodeRect = Schema.decodeUnknownEffect(Schema.Union([Rect.pipe(Schema.encodeKeys({ bounds: 'artboardRect' })), Rect.pipe(Schema.encodeKeys({ bounds: 'visibleBounds' }))]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Illustrator };
