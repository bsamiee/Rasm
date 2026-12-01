import { layerDigest } from '@effect/platform-node/NodeCrypto';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Target } from '@rasm/application-tools/target';
import { ApplicationTools } from '@rasm/application-tools/toolkit';
import { Darwin } from '@rasm/darwin';
import { FontName, Typeset } from '@rasm/indesign/requests/records';
import { Job } from '@rasm/launchd';
import { Installed } from '@rasm/macos-automation/application/installed';
import { AutomationClient } from '@rasm/macos-automation/client';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { serve } from '@rasm/mcp/cli';
import { LinkedTools } from '@rasm/mcp/linked-tools';
import { Upstream } from '@rasm/mcp/upstream';
import { Specifier } from '@rasm/object-model/specifier';
import { Link } from '@rasm/rpc/link';
import { teardown } from '@rasm/telemetry/node';
import { TypographyTools } from '@rasm/typography-tools';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Dialogs, Evaluation, Render } from '@rasm/uxp/requests';
import { Array, Context, Duration, Effect, FileSystem, Layer, Option, Predicate, Schema, Struct } from 'effect';
import { Applications } from '#/applications';
import { Declarations, declarations } from '#/declarations';
import { Native } from '#/native';
import manifest from '#/package.json' with { type: 'json' };
import { scripts } from '#/scripts';

// --- [COMPOSITION] ---------------------------------------------------------------------

const tools = Effect.fnUntraced(function* (identifier: string) {
    const links = yield* Link.listen(Evaluation.Rpcs.merge(Render.Rpcs, Typeset.Rpcs, InterfaceDescription.Rpcs, LinkedTools.Rpcs).middleware(Dialogs), UxpManifest.origin);
    const [applications, files, built] = yield* Effect.all([Applications, FileSystem.FileSystem, Effect.map(Effect.context<AutomationClient | Installed | Effect.Services<typeof Target.Watches>>(), Context.pick(AutomationClient, Installed, Target.Watches))]);
    yield* Upstream.serve([Upstream.fromLinks(links), Native.upstreams], { route: applications.route });
    yield* declarations;
    const typesetting = Link.serves(Typeset.Rpcs);
    const typesetter = Target.current.pipe(
        Effect.flatMap(({ row }) => links.call(Predicate.and(Link.runsIn(row), typesetting), `linked plugin of ${row.name} serving typesetting`)),
        Effect.provide(built),
    );
    const readSource = Effect.fnUntraced(function* (client: Effect.Success<typeof typesetter>, name: string, text: string) {
        const file = yield* files.makeTempFileScoped({ suffix: '.otf' });
        const found = yield* client('fontSource', { name, text, file });
        return yield* Effect.transposeOption(Option.map(found, ({ file: path, postscriptName }) => files.readFile(path).pipe(Effect.bindTo('data'), Effect.map(Struct.assign({ postscriptName })))));
    }, Effect.scoped);
    return Layer.merge(
        ApplicationTools.layer({
            descriptions: {
                applications: 'each Adobe product lists its Beta first, the form a product code or name opens',
                view: 'object renders a document, page, spread, artboard, layer, composition, or sequence from its object specifier through the linked plugin of the target, no window needed',
                diagnostics: 'an Adobe application adds its UXP log lines',
            },
            script: {
                description: `code is a TypeScript function body, return giving its result, run through the newest script engine of the target (a linked plugin, do script uxpscript, Acrobat JavaScript, or ExtendScript), a failure naming the body line. Acrobat bodies reach app, this, event, security, spell, util, Report, and every object read from them through stand-ins that answer each dialog as dismissed without showing it, or refuse it naming the member and the parameter that avoids it (a dirty closeDoc, execMenuItem SaveAs or Open, a picker with no stated cancel value); code a body hands Acrobat as a string (Function, indirect eval, setTimeOut, action scripts) runs against the real app and shows its dialogs. UXP bodies take their host module from require('<host>') (${Declarations.checked.join(', ')}), checked first against its declarations, a wrong member, type, read-only write, or enumeration value refused with a link to atelier://object-model/{host}/{name}`,
                run: (yield* scripts(links, identifier)).run,
            },
            render: Effect.fnUntraced(function* (row, id) {
                const [target, client] = yield* Effect.all([Schema.decodeEffect(Specifier.FromString)(id), links.call(Predicate.and(Link.runsIn(row), Link.serves(Render.Rpcs)), `linked plugin of ${row.name} rendering objects`)]);
                return { image: (yield* client('render', { target })).image, title: target.leaf };
            }),
            logs: applications.logs,
            source: (row) => {
                const serving = Predicate.and(Link.runsIn(row), Link.serves(InterfaceDescription.Rpcs));
                return Effect.when(
                    Effect.map(links.call(serving, `linked plugin of ${row.name} describing its interface`), (client) => ({
                        describe: (payload) => Effect.map(Effect.all([client('describe', payload), applications.toolbar(row)]), ([described, declared]) => InterfaceDescription.fold(described, declared)),
                        operate: (operation) => client('operate', operation),
                    })),
                    Effect.map(links.peers, Array.some(serving)),
                );
            },
        }),
        TypographyTools.layer({
            available: Effect.map(links.peers, Array.some(typesetting)),
            typesetter: Effect.map(typesetter, (client) => ({
                runs: (target) => client('runs', { target }),
                font: (name) => Effect.flatMap(client('font', { name }), Schema.encodeEffect(FontName.Result)),
                source: (name, text) => readSource(client, name, text),
                kern: (request) => client('kerns', request),
                typeset: (request) => client('typeset', request),
            })),
        }),
    );
}, Layer.unwrap);
Effect.gen(function* () {
    const { identifier, version, address, descriptors, exitTimeout, preferences } = yield* Job;
    const exitWindow = Option.map(exitTimeout, Duration.divideUnsafe(2));
    const { layer: application, ended } = yield* AutomationClient.fromBundle(exitWindow);
    return yield* serve(
        { description: manifest.description, version, identifier },
        {
            instructions: [
                'Atelier drives the Adobe applications installed on this Mac (InDesign, Photoshop, Illustrator, After Effects, Premiere Pro, Media Encoder, Acrobat): their documents, windows, dialogs, scripts, and typography. Search for its tools for any task in one of those applications, and work in the Beta of each, which a product code or name opens, opening a year release by its listed name only for a file that needs it.',
                "Change document content through scripts in the application's own object model, and drive the interface through its Accessibility tree only where scripts cannot reach, such as dialogs and panels.",
                Declarations.instruction,
                "Opening an application launches it in the background or targets its running instance; closing it reports each unsaved document's save dialog as an event, and an application comes forward by itself to show one, so save or close its documents through a script first.",
                'An Adobe plugin linked from a running application adds tools of its own, reports host events among the events, and renders its documents for view of object while that application runs.',
                Native.instruction,
            ],
            settings: [...ApplicationTools.settings, Applications.Registry],
        },
        { address, descriptors, gracefulShutdownTimeout: exitWindow, provider: preferences },
        tools(identifier).pipe(Layer.provide(Target.layer), Layer.provide(Layer.provideMerge(Declarations.layer, Layer.provideMerge(Installed.layer(Applications.fromInstallations), Applications.layer))), Layer.provide([layerNodeHttpOptions({ keepAlive: true }), layerDigest]), Layer.provideMerge(application)),
        ended,
    );
}).pipe(Effect.provide(Layer.provideMerge(Layer.merge(Job.layer, Darwin.layerTelemetry), layer)), runMain({ teardown }));
