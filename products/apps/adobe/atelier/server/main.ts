import 'effect/schema/SchemaJITCompiler/enable';
import { homedir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { ProductRegistry } from '@rasm/adobe-installation/product-registry';
import { AutomationTools } from '@rasm/automation-tools/toolkit';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Host } from '@rasm/darwin/host';
import { Launchd } from '@rasm/darwin/launchd';
import { Notifications } from '@rasm/darwin/notifications';
import { Processes } from '@rasm/darwin/processes';
import { KernelStatistics } from '@rasm/darwin/telemetry/kernel-statistics';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Cli } from '@rasm/mcp/cli.node';
import { Upstream } from '@rasm/mcp/client/upstream';
import { PeerTools } from '@rasm/mcp/protocol/peer-tools';
import { Specifier } from '@rasm/object-model/specifier';
import { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Duration, Effect, Function, Layer, Option, Path, Predicate, Schema } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { type Rpc, type RpcGroup, RpcSerialization } from 'effect/rpc';
import { AppServers } from '#/app-servers';
import { Applications } from '#/applications';
import { Declarations } from '#/declarations';
import manifest from '#/package.json' with { type: 'json' };
import { makeScriptRunner } from '#/script-runner';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSpecifier = Schema.decodeEffect(Specifier.FromString);

// --- [COMPOSITION] ---------------------------------------------------------------------

Effect.gen(function* () {
    const [{ identifier, version, executable, address, descriptors, exitTimeout, preferences }, path] = yield* Effect.all([Launchd, Path.Path]);
    const exitWindow = Option.map(exitTimeout, Duration.divideUnsafe(2));
    const { layer: application, ended } = yield* AutomationClient.fromBundle(executable, exitWindow);
    return yield* Cli.serve({
        manifest: { description: manifest.description, version, identifier },
        instructions: [
            'Atelier drives Adobe InDesign, Photoshop, Illustrator, After Effects, Premiere Pro, Media Encoder, and Acrobat on this Mac. Search for its tools for any task in one of them, and open a year release only for a file its Beta cannot serve.',
            Declarations.instruction,
            'Change document content through scripts, and drive the interface only where scripts cannot reach.',
            'An application comes forward to show a save dialog: save or close its documents through a script before closing it.',
            'InDesign adds document tools while its plugin is linked.',
            AppServers.instruction,
        ],
        settings: [...AutomationTools.settings, Applications.Registry],
        address,
        descriptors,
        gracefulShutdownTimeout: exitWindow,
        provider: preferences,
        app: Layer.unwrap(
            Effect.gen(function* () {
                const links = yield* Peer.listen(UxpPeer.group(UxpPeer.Evaluate.merge(UxpPeer.Render, InterfaceDescription.Rpcs, PeerTools.Rpcs)), UxpPeer.listener()).pipe(Effect.provide(RpcSerialization.layerJson));
                type Connected = Effect.Success<typeof links.peers>[number];
                const applications = yield* Applications;
                yield* Upstream.serve(
                    [Upstream.fromPeers(links.changes, { label: ({ identity }: Connected) => `${identity.plugin} in ${Predicate.isString(identity.application) ? identity.application : path.parse(fileURLToPath(identity.application)).name}`, events: ({ client }) => client.events() }), AppServers.upstreams],
                    { route: applications.route },
                );
                yield* Declarations.resources;
                const matching =
                    <Sub extends Rpc.Any>(row: { readonly url: URL; readonly name: string }, group: RpcGroup.RpcGroup<Sub>) =>
                    (peer: Connected) =>
                        UxpPeer.runsIn(row)(peer.identity) && peer.serves(group);
                return AutomationTools.layer({
                    descriptions: {
                        applications: 'a product code or name opens the Beta of an Adobe product, and a year release opens by its listed name',
                        view: 'object renders a document, page, spread, page item, artboard, layer, composition, or sequence through the linked plugin of the target, without a window',
                        diagnostics: 'an Adobe application adds its UXP log lines',
                    },
                    script: {
                        description: `code is a TypeScript function body returning its result. It runs in the target's linked plugin, or else via the script command as InDesign UXP, Acrobat JavaScript, or ExtendScript; failures report the body line. Only linked plugins support await and resolve(specifier). UXP scripts load their host module with require('<host>'). ${Declarations.checked.join(', ')} scripts are type-checked before running, linking any broken declarations. Acrobat scripts access host objects through proxies that dismiss or refuse dialogs, while dynamic code strings (Function, indirect eval, setTimeOut, action scripts) still display dialogs`,
                        run: yield* makeScriptRunner(links, identifier),
                    },
                    render: Effect.fnUntraced(function* (row, id) {
                        const [target, { client }] = yield* Effect.all([decodeSpecifier(id), links.peers.pipe(Effect.flatMap((peers) => SearchError.single(peers.filter(matching(row, UxpPeer.Render)), { subject: `linked plugin of ${row.name} rendering objects`, names: ({ key }) => [key] })))]);
                        return { image: (yield* client.render({ target })).image, title: target.leaf };
                    }),
                    logs: applications.logs,
                    source: (row) =>
                        Effect.map(links.peers, (peers) =>
                            Option.map(Array.findFirst(peers, matching(row, InterfaceDescription.Rpcs)), ({ client }) => ({
                                describe: (payload) => Effect.map(Effect.all([client.describe(payload), applications.toolbar(row)], { concurrency: 'unbounded' }), Function.tupled(InterfaceDescription.applyTools)),
                                operate: client.operate,
                            })),
                        ),
                });
            }),
        ).pipe(
            Layer.provide(
                Declarations.make.pipe(
                    Layer.effect(Declarations),
                    Layer.merge(Layer.effect(Applications, Applications.make)),
                    Layer.provideMerge(Layer.effect(ApplicationCatalog, ApplicationCatalog.make(ProductRegistry.fromInstallations))),
                    Layer.provideMerge([Layer.effect(ProductRegistry, Applications.Registry), Layer.succeed(PreferencesFolder, path.join(homedir(), 'Library', 'Preferences'))]),
                ),
            ),
            Layer.provide(layerNodeHttpOptions({ keepAlive: true })),
            Layer.provideMerge(application),
        ),
        ending: ended,
    });
}).pipe(
    Effect.provide(
        Layer.mergeAll(Layer.effect(Launchd, Launchd.make), Layer.effect(Host, Host.make), UnifiedLog, KernelStatistics).pipe(
            Layer.provide(Layer.effect(Processes, Processes.make)),
            Layer.provide([Layer.effect(CoreFoundation, CoreFoundation.make), Layer.effect(Notifications, Notifications.make), SecureRandom.layerWebCrypto]),
            Layer.provide(Layer.effect(Ffi, Ffi.make)),
            Layer.provideMerge(layer),
        ),
    ),
    runMain({ teardown: NodeTelemetry.teardown }),
);
