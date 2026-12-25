import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { preserveProperties } from '@rasm/object-model/preserve-properties';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Array, Context, Effect, Layer, Path, Predicate, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Application = HostObject({ name: Schema.NonEmptyString, path: Schema.NonEmptyString, userInteractionLevel: Schema.String, documents: HostObject.Collection, getSelectedToolName: HostObject.Callable, selectTool: HostObject.Callable });
const Document = HostObject({ fullName: Schema.Unknown, ...Struct.Record(['artboards', 'layers', 'pageItems'], HostObject.Collection), getPageItemFromUuid: HostObject.Callable, imageCapture: HostObject.Callable });
const Bounds = Schema.Struct({ bounds: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]) });
interface CaptureOptions {
    readonly resolution?: number;
    readonly transparency?: boolean;
    readonly antiAliasing?: boolean;
    readonly matte?: boolean;
    readonly matteColor?: Readonly<Record<'red' | 'green' | 'blue', number>>;
}
const Globals = Schema.Struct({ UserInteractionLevel: Schema.Struct({ DONTDISPLAYALERTS: Schema.String }), ImageCaptureOptions: Schema.declare((value): value is new (options: Pick<CaptureOptions, 'resolution' | 'transparency' | 'antiAliasing'>) => object => Predicate.isFunction(value)) });

class Illustrator extends Context.Service<Illustrator>()('@rasm/illustrator/application/Illustrator', {
    make: Effect.map(Effect.all([UxpHost.require('illustrator', Schema.Struct({ app: Application })), Effect.suspend(() => decodeGlobals(globalThis))]), ([{ app }, globals]) => ({
        ...globals,
        app,
        containment: new Containment(app, {
            document: Containment.kind({ items: ({ documents }: typeof Application.Type) => documents, key: { fullName: Struct.get('fullName') }, is: Schema.is(Document)<object> }),
            artboard: Containment.kind({ items: ({ artboards }: typeof Document.Type) => artboards }),
            layer: Containment.kind({ items: ({ layers }: typeof Document.Type) => layers }),
            pageItem: Containment.kind({ items: ({ pageItems }: typeof Document.Type) => pageItems, key: { uuid: Struct.get('uuid') }, by: { uuid: (document, uuid) => document.getPageItemFromUuid(uuid) }, is: isPageItem<object>, owner: ({ parentDocument }) => parentDocument }),
        }),
    })),
}) {
    static readonly bundle = Illustrator.use(({ app }) => Path.Path.use((path) => path.toFileUrl(path.join(app.path, `${app.name}.app/`))));

    // --- [OBJECTS]

    static readonly resolveDocument = (target: Specifier) =>
        Illustrator.use(({ containment }) => containment.resolve(Specifier.make({ steps: Array.take(target.steps, 1) }))).pipe(Effect.flatMap((object) => Effect.mapError(decodeDocument(object), SearchError.from({ _tag: 'Missing' }, 'document', { query: target.path }))));

    // --- [EXECUTION]

    static readonly suppressDialogs = Illustrator.use(({ app, UserInteractionLevel }) => preserveProperties(app, { userInteractionLevel: UserInteractionLevel.DONTDISPLAYALERTS }));
    static readonly execute = (code: string) => Illustrator.use(({ containment }) => containment.evaluate(code));
    static readonly render = Effect.fnUntraced(function* (target: Specifier, file: File, { resolution = 72, transparency = true, antiAliasing = true, ...matte }: CaptureOptions = {}) {
        const [{ containment, ImageCaptureOptions }, document] = yield* Effect.all([Illustrator, Illustrator.resolveDocument(target)]);
        const object = yield* containment.resolve(target);
        const { bounds } = yield* Effect.mapError(decodeBounds(object), SearchError.from({ _tag: 'Missing' }, 'document, artboard, or page item', { query: target.path }));
        yield* Effect.try({ try: () => document.imageCapture(file, bounds, Object.assign(new ImageCaptureOptions({ resolution, transparency, antiAliasing }), matte)), catch: ObjectModelError.refused(`imageCapture of ${bounds.join(' ')} to ${file.nativePath}`) });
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

const isPageItem = Schema.is(Schema.Struct({ uuid: Schema.String, parentDocument: Schema.Unknown }));
const decodeGlobals = Schema.decodeUnknownEffect(Globals);
const decodeDocument = Schema.decodeUnknownEffect(Document);
const decodeBounds = Schema.decodeUnknownEffect(Schema.Union([Bounds.pipe(Schema.encodeKeys({ bounds: 'artboardRect' })), Bounds.pipe(Schema.encodeKeys({ bounds: 'visibleBounds' }))]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Illustrator };
