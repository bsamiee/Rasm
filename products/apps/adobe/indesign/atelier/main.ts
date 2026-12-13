import { events } from '@rasm/indesign/events';
import { render } from '@rasm/indesign/render';
import { InDesign } from '@rasm/indesign/scripting/application';
import { Controls } from '@rasm/indesign/workspace/controls';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { PeerTools } from '@rasm/mcp/protocol/peer-tools';
import { ObjectModelError } from '@rasm/object-model/errors';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer, Option, Result, Schema, Semaphore, Stream, Struct } from 'effect';
import { InDesignTools } from '#/tools';
import { typesetting } from '#/typesetting';

// --- [COMPOSITION] ---------------------------------------------------------------------

const permit = Semaphore.makeUnsafe(1);
const scripting = Semaphore.takeScoped(permit, 1).pipe(Effect.andThen(InDesign.suppressDialogs), Effect.asVoid);
const described = InterfaceDescription.serve(InterfaceDescription.merge(InterfaceDescription.fromToolbar(Controls.toolbar), Controls.workspace));
const decodeApplication = Schema.decodeUnknownEffect(UxpHost.Application);

UxpPlugin.serve({
    layer: Layer.effect(InDesign, InDesign.make),
    connect: (manifest) =>
        UxpPeer.connect(manifest, {
            application: InDesign.use(({ app }) => Effect.tryPromise({ try: () => app.fullName, catch: ObjectModelError.refused('application fullName') })).pipe(Effect.flatMap(decodeApplication), Effect.map(Struct.get('url'))),
            group: UxpPeer.Render.merge(InterfaceDescription.Rpcs, PeerTools.Rpcs),
            handlers: Layer.mergeAll(
                InDesignTools,
                UxpPeer.Render.layer((target) => UxpHost.renderFile((file) => render(target, file.nativePath))),
                described.handlers,
            ),
            events: Stream.merge(
                events(({ app, Document }) => [app, [Document.AFTER_OPEN, Document.AFTER_SAVE, Document.BEFORE_CLOSE]]).pipe(
                    Stream.filterMap(({ eventType, target }) => (InDesign.document(target) ? Result.succeed({ name: eventType, target: Option.some(target.toSpecifier()), detail: Option.none() }) : Result.failVoid)),
                ),
                described.pointer,
            ),
            dialogs: scripting,
        }),
    panels: { typesetting: typesetting(scripting) },
}).pipe(Effect.runFork);
