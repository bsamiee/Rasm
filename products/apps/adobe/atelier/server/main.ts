import { parse } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layerDigest } from '@effect/platform-node/NodeCrypto';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { Target } from '@rasm/application-tools/target';
import { ApplicationTools } from '@rasm/application-tools/toolkit';
import { Job } from '@rasm/darwin/launchd';
import { UnifiedLog } from '@rasm/darwin/log';
import { KernelStatistics } from '@rasm/darwin/metrics';
import { FontName, Typeset } from '@rasm/indesign/requests/records';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog';
import { AutomationClient } from '@rasm/macos-automation/client';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Cli } from '@rasm/mcp/cli';
import { LinkedTools } from '@rasm/mcp/linked-tools';
import { Upstream } from '@rasm/mcp/upstream';
import { Specifier } from '@rasm/object-model/specifier';
import { Peer } from '@rasm/rpc/peer';
import { Unmatched } from '@rasm/search/unmatched';
import { NodeTelemetry } from '@rasm/telemetry/node';
import { TypographyTools } from '@rasm/typography-tools';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Dialogs, Evaluation, Render, UxpPeer } from '@rasm/uxp/requests';
import { Array, Context, Duration, Effect, FileSystem, Layer, Option, Predicate, Schema, Struct } from 'effect';
import { type Rpc, type RpcGroup, RpcSerialization } from 'effect/rpc';
import { Applications } from '#/applications';
import { Declarations, declarations } from '#/declarations';
import { Native } from '#/native';
import manifest from '#/package.json' with { type: 'json' };
import { scripts } from '#/scripts';

// --- [COMPOSITION] ---------------------------------------------------------------------

const tools = Effect.fnUntraced(function* (identifier: string) {
    const links = yield* Peer.listen(UxpPeer.Rpcs.merge(Evaluation.Rpcs.merge(Render.Rpcs, Typeset.Rpcs, InterfaceDescription.Rpcs, LinkedTools.Rpcs).middleware(Dialogs)), {
        path: UxpPeer.path,
        origin: UxpManifest.origin,
        peer: UxpPeer,
        key: UxpPeer.key,
    }).pipe(Effect.provide(RpcSerialization.layerJson));
    type Connected = Effect.Success<typeof links.peers>[number];
    const [applications, files, built] = yield* Effect.all([Applications, FileSystem.FileSystem, Effect.map(Effect.context<AutomationClient | ApplicationCatalog>(), Context.pick(AutomationClient, ApplicationCatalog))]);
    const label = ({ identity: { application, plugin } }: Connected) => `${plugin} in ${Predicate.isString(application) ? application : parse(fileURLToPath(application)).name}`;
    yield* Upstream.serve([Upstream.fromPeers(links.changes, { label, events: ({ client }) => client.events() }), Native.upstreams], { route: applications.route });
    yield* declarations;
    const matching =
        <Sub extends Rpc.Any>(row: { readonly url: URL; readonly name: string }, group: RpcGroup.RpcGroup<Sub>) =>
        (peer: Connected) =>
            UxpPeer.runsIn(row)(peer.identity) && peer.serves(group);
    const pick = (holds: Predicate.Predicate<Connected>, subject: string) => links.peers.pipe(Effect.map(Array.filter(holds)), Effect.flatMap(Unmatched.single(subject, Option.none(), ({ key }) => [key])));
    const typesetter = Target.current.pipe(
        Effect.flatMap(({ row }) => pick(matching(row, Typeset.Rpcs), `linked plugin of ${row.name} serving typesetting`)),
        Effect.provide(built),
    );
    const readSource = Effect.fnUntraced(function* (client: Connected['client'], name: string, text: string) {
        const file = yield* files.makeTempFileScoped({ suffix: '.otf' });
        const found = yield* client.fontSource({ name, text, file });
        return yield* Effect.transposeOption(Option.map(found, ({ file: path, postscriptName }) => files.readFile(path).pipe(Effect.bindTo('data'), Effect.map(Struct.assign({ postscriptName })))));
    }, Effect.scoped);
    return Layer.merge(
        ApplicationTools.layer({
            descriptions: {
                applications: 'a product code or name opens the Beta of an Adobe product, and a year release opens by its listed name',
                view: 'object renders a document, page, spread, page item, artboard, layer, composition, or sequence through the linked plugin of the target, without a window',
                diagnostics: 'an Adobe application adds its UXP log lines',
            },
            script: {
                description: `code is a TypeScript function body that returns its result. It runs in the linked plugin of the target, else through its script command as InDesign UXP, Acrobat JavaScript, or ExtendScript, and a failure names the body line. Linked plugin bodies alone take await and resolve(specifier). UXP bodies load their module with require('<host>'). ${Declarations.checked.join(', ')} bodies are checked before they run, and a refusal links each declaration they broke. Acrobat bodies reach host objects through stand-ins that dismiss each dialog or refuse it by member and parameter, and code given to Acrobat as a string (Function, indirect eval, setTimeOut, action scripts) shows its dialogs`,
                run: (yield* scripts(links, identifier)).run,
            },
            render: Effect.fnUntraced(function* (row, id) {
                const [target, { client }] = yield* Effect.all([Schema.decodeEffect(Specifier.FromString)(id), pick(matching(row, Render.Rpcs), `linked plugin of ${row.name} rendering objects`)]);
                return { image: (yield* client.render({ target })).image, title: target.leaf };
            }),
            logs: applications.logs,
            source: (row) =>
                Effect.map(links.peers, (peers) =>
                    Option.map(Array.findFirst(peers, matching(row, InterfaceDescription.Rpcs)), ({ client }) => ({
                        describe: (payload) => Effect.map(Effect.all([client.describe(payload), applications.toolbar(row)]), ([described, declared]) => InterfaceDescription.applyTools(described, declared)),
                        operate: (operation) => client.operate(operation),
                    })),
                ),
        }),
        TypographyTools.layer({
            available: Effect.map(links.peers, Array.some(Peer.serves(Typeset.Rpcs))),
            typesetter: Effect.map(typesetter, ({ client }) => ({
                runs: (target) => client.runs({ target }),
                font: (name) => Effect.flatMap(client.font({ name }), Schema.encodeEffect(FontName.Result)),
                source: (name, text) => readSource(client, name, text),
                kern: (request) => client.kerns(request),
                typeset: (request) => client.typeset(request),
            })),
        }),
    );
}, Layer.unwrap);
Effect.gen(function* () {
    const { identifier, version, executable, address, descriptors, exitTimeout, preferences } = yield* Job;
    const exitWindow = Option.map(exitTimeout, Duration.divideUnsafe(2));
    const { layer: application, ended } = yield* AutomationClient.fromBundle(executable, exitWindow);
    return yield* Cli.serve({
        manifest: { description: manifest.description, version, identifier },
        instructions: [
            'Atelier drives Adobe InDesign, Photoshop, Illustrator, After Effects, Premiere Pro, Media Encoder, and Acrobat on this Mac. Search for its tools for any task in one of them, and open a year release only for a file its Beta cannot serve.',
            Declarations.instruction,
            'Change document content through scripts, and drive the interface only where scripts cannot reach.',
            'An application comes forward to show a save dialog: save or close its documents through a script before closing it.',
            'InDesign adds document and typography tools while its plugin is linked.',
            Native.instruction,
        ],
        settings: [...ApplicationTools.settings, Applications.Registry],
        address,
        descriptors,
        gracefulShutdownTimeout: exitWindow,
        provider: preferences,
        app: tools(identifier).pipe(Layer.provide(Layer.provideMerge(Declarations.layer, Applications.layer)), Layer.provide([layerNodeHttpOptions({ keepAlive: true }), layerDigest]), Layer.provideMerge(application)),
        ending: ended,
    });
}).pipe(Effect.provide(Layer.provideMerge(Layer.mergeAll(Job.layer, UnifiedLog, KernelStatistics), layer)), runMain({ teardown: NodeTelemetry.teardown }));
