import { Containment } from '@rasm/object-model/containment';
import { HostObject } from '@rasm/object-model/host-object';
import { UxpHost } from '@rasm/uxp/host';
import { Context, Effect, Layer, Path, Predicate, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Application = HostObject({
    name: Schema.NonEmptyString,
    path: Schema.NonEmptyString,
    userInteractionLevel: Schema.String,
    documents: UxpHost.Collection,
    getSelectedToolName: HostObject.Callable,
    selectTool: HostObject.Callable,
});
const Module = Schema.Struct({ app: Application });
const Filed = Schema.Struct({ fullName: Schema.Unknown });
const Document = HostObject({ ...Filed.fields, artboards: UxpHost.Collection, layers: UxpHost.Collection, pageItems: UxpHost.Collection, getPageItemFromUuid: HostObject.Callable, imageCapture: HostObject.Callable });
const Identified = Schema.Struct({ uuid: Schema.String });
const PageItem = Identified.mapFields(Struct.assign({ parentDocument: Schema.Unknown }));
const Globals = Schema.Struct({ UserInteractionLevel: Schema.Struct({ DONTDISPLAYALERTS: Schema.String }), ImageCaptureOptions: Schema.declare((value: unknown): value is new (options: object) => object => Predicate.isFunction(value)) });

// --- [SERVICES] ------------------------------------------------------------------------

const isDocument = Schema.is(Document)<object>;
const isPageItem = Schema.is(PageItem)<object>;
class Illustrator extends Context.Service<Illustrator>()('@rasm/illustrator/scripting/application/Illustrator', {
    make: Effect.map(Effect.all([UxpHost.require('illustrator', Module), Effect.suspend(() => Schema.decodeUnknownEffect(Globals)(globalThis))]), ([{ app }, globals]) => ({
        ...globals,
        app,
        containment: new Containment(app, {
            document: Containment.kind({ items: ({ documents }: typeof Application.Type) => documents, key: Filed, is: isDocument }),
            artboard: Containment.kind({ items: ({ artboards }: typeof Document.Type) => artboards }),
            layer: Containment.kind({ items: ({ layers }: typeof Document.Type) => layers }),
            pageItem: Containment.kind({ items: ({ pageItems }: typeof Document.Type) => pageItems, key: Identified, by: { uuid: (document, uuid) => document.getPageItemFromUuid(uuid) }, is: isPageItem, owner: ({ parentDocument }) => parentDocument }),
        }),
    })),
}) {
    static readonly Document = Document;
    static readonly application = Illustrator.use(({ app }) => Path.Path.use((path) => path.toFileUrl(`${app.path}/${app.name}.app/`)));
    static readonly suppressDialogs = Illustrator.use(({ app, UserInteractionLevel }) => UxpHost.preserve(app, { userInteractionLevel: UserInteractionLevel.DONTDISPLAYALERTS }));
    static readonly execute = (code: string) => Illustrator.use(({ containment }) => UxpHost.execute(containment, code));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const illustratorLayer = Layer.effect(Illustrator, Illustrator.make);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Illustrator, illustratorLayer };
