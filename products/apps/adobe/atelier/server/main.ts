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
import { main } from '@rasm/process/main.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Effect, Function, Layer, Option, Path, Predicate, Schema, Stream } from 'effect';
import { ApplicationMcpServers } from '#/application-mcp-servers';
import { Applications } from '#/applications';
import { Declarations } from '#/declarations';
import { makeLinkedPlugins } from '#/linked-plugins';
import manifest from '#/package.json' with { type: 'json' };
import { makeScriptRunner } from '#/script-runner';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSpecifier = Schema.decodeEffect(Specifier.FromString);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

main()(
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
                const [path, { identifier }, toolSpecs, { identify, logs }] = yield* Effect.all([Path.Path, Cli, Applications.toolSpecs, AdobeInstallation]);
                const links = yield* UxpPeer.listen({ protocols: [InterfaceRpcs, PeerTools] });
                const plugins = yield* makeLinkedPlugins(links, identifier);

                const pluginTools = Stream.unwrap(
                    Effect.map(Applications.bind, (bind) => {
                        const attach = Function.memoize((source: Upstream<UxpPeer>) => bind(source, plugins.owner(source.peer)));
                        return Upstream.peers(links.changes, {
                            label: ({ identity }: Effect.Success<typeof links.current>[number]) => `${identity.plugin} in ${Predicate.isString(identity.application) ? identity.application : path.parse(fileURLToPath(identity.application)).name}`,
                            events: ({ client }) => client.events(),
                        }).pipe(Stream.map(Array.map(attach)));
                    }),
                );

                const upstreams = Layer.unwrap(Effect.map(Applications.route, (route) => Upstream.layer([pluginTools, ApplicationMcpServers.upstreams], { route })));

                const automation = AutomationToolkit.layer({
                    identify,
                    descriptions: {
                        applications: 'a product code or name opens the Beta of an Adobe product, and a year release opens by its listed name',
                        view: 'object renders a document, page, spread, page item, artboard, layer, composition, or sequence through the linked plugin of the target, without a window',
                        inspect: 'Use the semantic tree for linked UXP controls and native queries for macOS elements. Application diagnostics include available UXP logs.',
                    },
                    script: {
                        description: `code is a TypeScript function body returning its result. It runs in the target's linked plugin, or via a supported script command as InDesign UXP, Acrobat JavaScript, or ExtendScript. Failures include the body line when available. Discovery, compilation and execution share the within budget. When delivery is uncertain, inspect the target before repeating a change. Only linked plugins support await and resolve(specifier). UXP scripts load their host module with require('<host>'). UXP scripts of ${Declarations.typeCheckedHosts.join(', ')} are type-checked before running, linking any broken declarations. Acrobat scripts access host objects through proxies that dismiss or refuse dialogs, while dynamic code strings (Function, indirect eval, setTimeOut, action scripts) still display dialogs.`,
                        run: yield* makeScriptRunner(plugins),
                    },
                    render: Effect.fnUntraced(function* (application, id) {
                        const target = yield* decodeSpecifier(id);
                        const { client } = yield* plugins.require(application, UxpPeer.Render);
                        return { image: (yield* client.render({ target })).image, title: target.leaf };
                    }),
                    logFolders: (application) => Effect.map(logs(application), Option.toArray),
                    source: (application, watched) =>
                        Effect.map(plugins.lookup({ application, watched }, InterfaceRpcs), ({ peer }) =>
                            Option.map(peer, ({ identity, client }) => {
                                const owner = plugins.owner(identity, watched.instance);
                                return {
                                    describe: (payload) => Effect.andThen(owner, () => Effect.map(Effect.all([client.describe(payload), toolSpecs(application)], { concurrency: 'unbounded' }), Function.tupled(InterfaceDescription.applyTools))),
                                    operate: (payload) => Effect.andThen(owner, () => client.operate(payload)),
                                };
                            }),
                        ),
                });

                return Layer.merge(upstreams, Declarations.resources).pipe(Layer.provideMerge(automation));
            }),
        ).pipe(
            Layer.provide(
                Declarations.layer.pipe(
                    Layer.provide(TypeScriptDeclarations.layerBundled(import.meta.dirname)),
                    Layer.provideMerge(
                        Applications.Registry.pipe(
                            Effect.map((registry) => AdobeInstallation.layer({ registry: Option.getOrUndefined(registry) })),
                            Layer.unwrap,
                        ),
                    ),
                ),
            ),
            Layer.provide(layerNodeHttpOptions({ keepAlive: true })),
        ),
    }),
);
