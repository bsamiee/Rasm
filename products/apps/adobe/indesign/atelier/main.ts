import { events } from '@rasm/indesign/events';
import { render } from '@rasm/indesign/render';
import { InDesign } from '@rasm/indesign/scripting/application';
import { Controls } from '@rasm/indesign/workspace/controls';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { PeerTools } from '@rasm/mcp/protocol/peer-tools';
import { ObjectModelError } from '@rasm/object-model/errors';
import type { Specifier } from '@rasm/object-model/specifier';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Option, Result, Schema, Stream, Struct } from 'effect';
import { InDesignTools } from '#/tools';
import { typesetting } from '#/typesetting';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeApplication = Schema.decodeUnknownEffect(UxpHost.Application);

// --- [COMPOSITION] ---------------------------------------------------------------------

const host = Object.assign(InDesign, {
    application: InDesign.use(({ app }) => Effect.tryPromise({ try: () => app.fullName, catch: ObjectModelError.refused('application fullName') })).pipe(Effect.flatMap(decodeApplication), Effect.map(Struct.get('url'))),
    render: (target: Specifier, { nativePath }: { readonly nativePath: string }) => render(target, nativePath),
    events: events(({ app, Document }) => [app, [Document.AFTER_OPEN, Document.AFTER_SAVE, Document.BEFORE_CLOSE]]).pipe(Stream.filterMap(({ eventType, target }) => (InDesign.document(target) ? Result.succeed({ name: eventType, target: Option.some(target.toSpecifier()), detail: Option.none() }) : Result.failVoid))),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(host, { interface: InterfaceDescription.merge(InterfaceDescription.fromToolbar(Controls.toolbar), Controls.workspace), tools: [PeerTools.Rpcs, InDesignTools], panels: { typesetting } }).pipe(Effect.runFork);
