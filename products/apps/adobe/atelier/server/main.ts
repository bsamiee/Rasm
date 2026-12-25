import 'effect/schema/SchemaJITCompiler/enable';
import { fileURLToPath } from 'node:url';
import { layerNodeHttpOptions } from '@effect/platform-node/NodeHttpClient';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { AutomationToolkit } from '@rasm/automation-tools/toolkit';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceRpcs } from '@rasm/macos-automation/interface/rpcs';
import { Cli } from '@rasm/mcp/cli.node';
import { PeerTools } from '@rasm/mcp/peer-tools';
import { Upstream } from '@rasm/mcp/upstream';
import { Specifier } from '@rasm/object-model/specifier';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { lookup } from '@rasm/search/lookup';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Effect, Function, Layer, Option, Path, Predicate, Schema } from 'effect';
import type { Rpc, RpcGroup } from 'effect/rpc';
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
        ].join('\n'),
        settings: [Applications.Registry],
        registrations: Layer.unwrap(
            Effect.gen(function* () {
                const [path, { identifier }, { toolSpecs }, { identify, logs }] = yield* Effect.all([Path.Path, Cli, Applications, AdobeInstallation]);
                const links = yield* UxpPeer.listen({ protocols: [InterfaceRpcs, PeerTools] });
                type Connected = Effect.Success<typeof links.current>[number];
                const matching =
                    <Sub extends Rpc.Any>(row: { readonly url: URL; readonly name: string }, group: RpcGroup.RpcGroup<Sub>) =>
                    (peer: Connected) =>
                        UxpPeer.runsIn(row)(peer.identity) && peer.serves(group);
                const plugins = Upstream.peers(links.changes, { label: ({ identity }: Connected) => `${identity.plugin} in ${Predicate.isString(identity.application) ? identity.application : path.parse(fileURLToPath(identity.application)).name}`, events: ({ client }) => client.events() });
                const upstreams = Layer.unwrap(Effect.map(Applications.route, (route) => Upstream.layer([plugins, ApplicationMcpServers.upstreams], { route })));
                const automation = AutomationToolkit.layer({
                    identify,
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
                        const [target, { client }] = yield* Effect.all([decodeSpecifier(id), links.current.pipe(Effect.flatMap((peers) => lookup(peers.filter(matching(row, UxpPeer.Render)), { subject: `linked plugin of ${row.name} rendering objects`, names: ({ key }) => [key] })))]);
                        return { image: (yield* client.render({ target })).image, title: target.leaf };
                    }),
                    logs: (row) => Effect.map(logs(row), Option.toArray),
                    source: (row) =>
                        Effect.map(links.current, (peers) =>
                            Option.map(Array.findFirst(peers, matching(row, InterfaceRpcs)), ({ client }) => ({ describe: (payload) => Effect.map(Effect.all([client.describe(payload), toolSpecs(row)], { concurrency: 'unbounded' }), Function.tupled(InterfaceDescription.applyTools)), operate: client.operate })),
                        ),
                });
                return Layer.merge(upstreams, Declarations.resources).pipe(Layer.provideMerge(automation));
            }),
        ).pipe(
            Layer.provide(
                Declarations.layer.pipe(
                    Layer.provide(TypeScriptDeclarations.layerBundled(import.meta.dirname)),
                    Layer.merge(Applications.layer),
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
