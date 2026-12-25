import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Host } from '@rasm/darwin/host';
import { Launchd } from '@rasm/darwin/launchd';
import { Notifications } from '@rasm/darwin/notifications';
import { Processes } from '@rasm/darwin/processes';
import { KernelStatistics } from '@rasm/darwin/telemetry/kernel-statistics';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { AutomationClient } from '@rasm/macos-automation/client';
import { InterfaceMapStore } from '@rasm/macos-automation/interface/map-store.node';
import { Cli } from '@rasm/mcp/cli.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import type { ServerHandle } from '@rasm/mcp/server';
import { Array, Context, Deferred, Duration, Effect, type FileSystem, Layer, Option, type Path, type PlatformError, Record, Struct } from 'effect';
import { type McpServer, Toolkit } from 'effect/ai';
import type { Command } from 'effect/cli';
import { SecureRandom } from 'effect/crypto';
import { notices } from '#/handle/notices';
import { ShownImages } from '#/handle/shown-images';
import { act } from '#/handlers/act';
import { applications } from '#/handlers/applications';
import { clipboard } from '#/handlers/clipboard';
import { diagnostics } from '#/handlers/diagnostics';
import { executeScript } from '#/handlers/execute-script';
import { inspect } from '#/handlers/inspect';
import { view } from '#/handlers/view';
import { Integration } from '#/integration';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bind = <P, A, E, R>(run: (given: P) => Effect.Effect<A, E, R | ServerHandle>) => Effect.map(Effect.context<R>(), (built) => (given: P) => Effect.updateContext(run(given), (request: Context.Context<ServerHandle>) => Context.merge(built, request)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const darwin: Layer.Layer<Launchd | Host, PlatformError.PlatformError, FileSystem.FileSystem> = Layer.mergeAll(Layer.effect(Launchd, Launchd.make), Layer.effect(Host, Host.make), UnifiedLog, KernelStatistics).pipe(
    Layer.provide(Layer.effect(Processes, Processes.make)),
    Layer.provide([Layer.effect(CoreFoundation, CoreFoundation.make), Layer.effect(Notifications, Notifications.make), SecureRandom.layerWebCrypto]),
    Layer.provide(Layer.effect(Ffi, Ffi.make)),
);
const toolkit = (rendersObjects: boolean) => Toolkit.make(Tools.applications, Tools.view(rendersObjects), Tools.inspect, Tools.clipboard, Tools.act, Tools.execute_script, Tools.diagnostics);
const handlers = Effect.all({ applications: bind(applications), view: bind(view), inspect: bind(inspect), clipboard: bind(clipboard), act: bind(act), execute_script: bind(executeScript), diagnostics: bind(diagnostics) });
const AutomationTools = {
    settings: [ShownImages.LongestSide] as const,
    layer: ({ descriptions, ...given }: { readonly descriptions?: Readonly<Partial<Record<Exclude<keyof ReturnType<typeof toolkit>['tools'], typeof Tools.execute_script.name>, string>>> } & Partial<(typeof Integration)['Service']> = {}): Layer.Layer<
        never,
        Layer.Error<ReturnType<typeof InterfaceMapStore.layer>>,
        Layer.Services<ReturnType<typeof InterfaceMapStore.layer>> | Layer.Services<typeof Target.layer> | Context.Service.Identifier<typeof ShownImages.LongestSide> | Cli | Host | Path.Path | McpServer.McpServer | McpServer.McpRequest.From<'Requires', ServerHandle>
    > => {
        const integration = { ...Integration.defaultValue(), ...given };
        const tools = toolkit(integration.render !== undefined);
        const registered = ToolCall.register(tools, { descriptions: { ...descriptions, [Tools.execute_script.name]: integration.script.description }, alwaysLoad: [Tools.applications.name, 'view', Tools.inspect.name, Tools.act.name] });
        return registered.pipe(
            Layer.effectDiscard,
            Layer.provide(tools.toLayer(handlers)),
            Layer.merge(notices),
            Layer.provide(Target.layer),
            Layer.provide(Layer.succeed(Integration, integration)),
            Layer.provide(Layer.unwrap(Cli.useSync(({ state, user }) => InterfaceMapStore.layer(state, user)))),
            Layer.provide(SecureRandom.layerWebCrypto),
        );
    },
    serve: <E, R, const Flags extends Parameters<typeof Command.withGlobalFlags>[1] = readonly []>({
        description,
        instructions,
        settings,
        app,
    }: {
        readonly description: string;
        readonly instructions: readonly string[];
        readonly settings?: Flags;
        readonly app: (context: { readonly identifier: string }) => Layer.Layer<never, E, R>;
    }) =>
        Launchd.use(({ identifier, version, executable, address, descriptors, exitTimeout, preferences }) => {
            const exitWindow = Option.map(exitTimeout, Duration.divideUnsafe(2));
            return Deferred.make<AutomationClient['Service']>().pipe(
                Effect.flatMap((connected) =>
                    Cli.serve({
                        manifest: { description, version, identifier },
                        instructions,
                        settings: [...AutomationTools.settings, ...(settings ?? Array.empty<never>())],
                        address,
                        descriptors,
                        gracefulShutdownTimeout: exitWindow,
                        provider: preferences,
                        app: app({ identifier }).pipe(
                            Layer.provideMerge(
                                AutomationClient.make(executable, Record.getSomes({ forceKillAfter: exitWindow })).pipe(
                                    Effect.tap((client) => Deferred.succeed(connected, client)),
                                    Layer.effect(AutomationClient),
                                ),
                            ),
                        ),
                        ending: Effect.flatMap(Deferred.await(connected), Struct.get('ended')),
                    }),
                ),
            );
        }).pipe(Effect.provide(darwin)),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationTools };
