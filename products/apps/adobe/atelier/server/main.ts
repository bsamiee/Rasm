import 'effect/schema/SchemaJITCompiler/enable';
import { fileURLToPath } from 'node:url';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { AutomationToolkit } from '@rasm/automation-tools/toolkit';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceRpcs } from '@rasm/macos-automation/interface/rpcs';
import { Cli } from '@rasm/mcp/cli.node';
import { Upstream } from '@rasm/mcp/client/upstream';
import { PeerTools } from '@rasm/mcp/protocol/peer-tools';
import { Specifier } from '@rasm/object-model/specifier';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { Peer } from '@rasm/rpc/transport/peer';
import { lookup } from '@rasm/search/lookup';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Effect, Function, Layer, Option, Path, Predicate, Schema } from 'effect';
import { type Rpc, type RpcGroup, RpcSerialization } from 'effect/rpc';
import { ApplicationMcpServers } from '#/application-mcp-servers';
import { Applications } from '#/applications';
import { Declarations } from '#/declarations';
import manifest from '#/package.json' with { type: 'json' };
import { makeScriptRunner } from '#/script-runner';

// --- [TYPES] ---------------------------------------------------------------------------

const decodeSpecifier = Schema.decodeEffect(Specifier.FromString);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Cli.run(
    AutomationToolkit.serve({
        description: manifest.description,
        instructions: [
            'Atelier drives Adobe InDesign, Photoshop, Illustrator, After Effects, Premiere Pro, Media Encoder, and Acrobat on this Mac. Search for its tools for any task in one of them, and open a year release only for a file its Beta cannot serve.',
            Declarations.instruction,
            'Change document content through scripts, and drive the interface only where scripts cannot reach.',
            'An application comes forward to show a save dialog: save or close its documents through a script before closing it.',
            'InDesign adds document tools while its plugin is linked.',
            ApplicationMcpServers.instruction,
        ],
        settings: [Applications.Registry],
        app: ({ identifier }) =>
            Layer.unwrap(
                Effect.gen(function* () {
                    const [path, applications] = yield* Effect.all([Path.Path, Applications]);
                    const links = yield* Peer.listen(UxpPeer.group(UxpPeer.Evaluate.merge(UxpPeer.Render, InterfaceRpcs, PeerTools.Rpcs)), UxpPeer.listener()).pipe(Effect.provide(RpcSerialization.layerJson));
                    type Connected = Effect.Success<typeof links.peers>[number];
                    yield* Upstream.serve(
                        [Upstream.fromPeers(links.changes, { label: ({ identity }: Connected) => `${identity.plugin} in ${Predicate.isString(identity.application) ? identity.application : path.parse(fileURLToPath(identity.application)).name}`, events: ({ client }) => client.events() }), ApplicationMcpServers.upstreams],
                        { route: applications.route },
                    );
                    yield* Declarations.resources;
                    const matching =
                        <Sub extends Rpc.Any>(row: { readonly url: URL; readonly name: string }, group: RpcGroup.RpcGroup<Sub>) =>
                        (peer: Connected) =>
                            UxpPeer.runsIn(row)(peer.identity) && peer.serves(group);
                    return AutomationToolkit.layer({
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
                            const [target, { client }] = yield* Effect.all([decodeSpecifier(id), links.peers.pipe(Effect.flatMap((peers) => lookup(peers.filter(matching(row, UxpPeer.Render)), { subject: `linked plugin of ${row.name} rendering objects`, names: ({ key }) => [key] })))]);
                            return { image: (yield* client.render({ target })).image, title: target.leaf };
                        }),
                        logs: applications.logs,
                        source: (row) =>
                            Effect.map(links.peers, (peers) =>
                                Option.map(Array.findFirst(peers, matching(row, InterfaceRpcs)), ({ client }) => ({
                                    describe: (payload) => Effect.map(Effect.all([client.describe(payload), applications.toolSpecs(row)], { concurrency: 'unbounded' }), Function.tupled(InterfaceDescription.applyTools)),
                                    operate: client.operate,
                                })),
                            ),
                    });
                }),
            ).pipe(
                Layer.provide(
                    Declarations.make.pipe(
                        Layer.effect(Declarations),
                        Layer.provide(TypeScriptDeclarations.layerBundled(import.meta.dirname)),
                        Layer.merge(Layer.effect(Applications, Applications.make)),
                        Layer.provideMerge(ApplicationCatalog.layer({ identify: (offered) => AdobeInstallation.use(({ identify }) => identify(offered)) })),
                        Layer.provideMerge(
                            Applications.Registry.pipe(
                                Effect.map((registry) => AdobeInstallation.layer({ registry })),
                                Layer.unwrap,
                            ),
                        ),
                    ),
                ),
                Layer.provide(layerNodeHttpOptions({ keepAlive: true })),
            ),
    }),
);
