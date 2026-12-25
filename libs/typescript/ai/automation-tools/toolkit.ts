import { DarwinHost } from '@rasm/darwin/host';
import { Launchd } from '@rasm/darwin/launchd';
import { KernelStatistics } from '@rasm/darwin/telemetry/kernel-statistics';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { AutomationClient } from '@rasm/macos-automation/client';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { Cli } from '@rasm/mcp/cli.node';
import type { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { SearchError } from '@rasm/search/errors';
import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
import { Array, Cause, Config, Context, Duration, Effect, HashMap, Layer, Option, Path, Record, Schema, String, Struct } from 'effect';
import { McpSchema, type Tool, Toolkit } from 'effect/ai';
import { type Command, Flag, GlobalFlag } from 'effect/cli';
import { SecureRandom } from 'effect/crypto';
import type { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { act } from '#/handlers/act';
import { applications } from '#/handlers/applications';
import { diagnostics } from '#/handlers/diagnostics';
import { inspect } from '#/handlers/inspect';
import { view } from '#/handlers/view';
import { notices } from '#/notices';
import { drivingApplications } from '#/skill';
import { Target } from '#/target';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Tools = (typeof AutomationTools)['tools'];
interface Script {
    readonly description: string;
    readonly run: (target: ApplicationInterface, code: string) => Effect.Effect<Tool.Success<Tools['execute_script']>, Error, AutomationClient>;
}
interface Options extends NonNullable<Parameters<typeof Target.make>[0]>, Omit<Parameters<typeof diagnostics>[0], 'serverLogFolders'> {
    readonly tools?: readonly (keyof Tools)[] | undefined;
    readonly descriptions?: Readonly<Partial<Record<Exclude<keyof Tools, 'execute_script'>, string>>> | undefined;
    readonly script?: Script | undefined;
    readonly render?: Parameters<typeof view>[0];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const withServices = <P, A, E, R>(run: (given: P) => Effect.Effect<A, E, R | Handle>) => Effect.map(Effect.context<R>(), (services) => (given: P) => Effect.updateContext(run(given), (request: Context.Context<Handle>) => Context.merge(services, request)));

const clipboard = Effect.fnUntraced(function* () {
    const [client, { current, hostState }, { addContent }, { longestSide }] = yield* Effect.all([AutomationClient, Target, ToolCall, AutomationTools.Limits]);
    const target = yield* current;
    const pasteboard = yield* client.pasteboard({ content: true });
    yield* pasteboard.content?._tag === 'image' ? Effect.flatMap(client.scale({ image: pasteboard.content.data, longestSide }), ({ png }) => addContent(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' }))) : Effect.void;
    const refs = yield* target.intern([pasteboard.locator]);
    const ref = yield* Effect.fromOption(HashMap.get(refs, pasteboard.locator), () => AutomationToolsError.of({ _tag: 'NotInterned' }, AutomationTools.tools.clipboard.name));
    return { clipboard: { ...pasteboard, ref }, ...(yield* hostState([target.watched.instance])) };
}, Effect.scoped);
const executeScript = (run: Script['run']) =>
    Effect.fnUntraced(function* ({ code }: Tool.Parameters<Tools['execute_script']>) {
        const { current, returnEarly } = yield* Target;
        const target = yield* current;
        yield* returnEarly(target.application, target.watched.instance);
        return yield* run(target, code);
    }, Effect.scoped);
const scriptCommand: Script = {
    description: 'code is the direct parameter of the script command in the target dictionary',
    run: Effect.fnUntraced(function* ({ application, watched }, code) {
        const client = yield* AutomationClient;
        const { script, command } = yield* client.dictionary({ url: application.url });
        yield* Effect.fromOption(script, SearchError.from({ _tag: 'Missing' }, `script command in the dictionary of ${application.name}`, { candidates: command.map(Struct.get('name')) }));
        const { reply, ...ran } = yield* client.execute({ instance: watched.instance, arguments: { direct: code } });
        return { result: Option.some(reply), ...ran };
    }),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Limit = Schema.Int.check(Schema.isGreaterThan(0));
const limitSetting = <const Name extends string>(name: Name, fallback: number, description: string) => GlobalFlag.Setting(name)({ flag: Flag.Int(name).pipe(Flag.withSchema(Limit), Flag.withFallbackConfig(Config.schema(Limit, String.split(name, '-'))), Flag.withDefault(fallback), Flag.withDescription(description)) });

const layerNoDeps = ({ tools = Struct.keys(AutomationTools.tools), descriptions, script = scriptCommand, render, source, logFolders, serverLogFolders }: Options & Pick<Parameters<typeof diagnostics>[0], 'serverLogFolders'> = {}) => {
    const offered = { ...AutomationTools.tools, ...(render === undefined && { view: AutomationTools.viewWithoutObjects }) };
    const served = Toolkit.make(...tools.map((name) => offered[name]));
    const handlers = Effect.all({
        applications: withServices(applications),
        view: withServices(view(render)),
        inspect: withServices(inspect),
        clipboard: withServices(clipboard),
        act: withServices(act),
        execute_script: withServices(executeScript(script.run)),
        diagnostics: withServices(diagnostics({ logFolders, serverLogFolders })),
    });
    return Server.toolkit(served, { descriptions: { ...descriptions, execute_script: script.description } }).pipe(Layer.provide(AutomationTools.toLayer(handlers)), Layer.merge(notices), Layer.merge(drivingApplications), Layer.provideMerge(Target.layer({ source })), Layer.provide(SecureRandom.layerWebCrypto));
};

const AutomationToolkit = {
    layerNoDeps,
    layer: <R = never>({ identify, ...options }: Options & NonNullable<Parameters<typeof ApplicationCatalog.layer<Error, R>>[0]> = {}): Layer.Layer<
        Target | ApplicationCatalog | InterfaceMaps,
        Layer.Error<typeof DarwinHost.layer> | Layer.Error<ReturnType<typeof ApplicationCatalog.layer<Error, R>>> | Layer.Error<ReturnType<typeof InterfaceMaps.layer>>,
        Cli | Path.Path | Layer.Services<ReturnType<typeof ApplicationCatalog.layer<Error, R>>> | Layer.Services<ReturnType<typeof InterfaceMaps.layer>> | Exclude<Layer.Services<ReturnType<typeof layerNoDeps>>, ApplicationCatalog | InterfaceMaps | DarwinHost>
    > =>
        Layer.unwrap(
            Effect.gen(function* () {
                const [{ logs, state }, path] = yield* Effect.all([Cli, Path.Path]);
                const url = yield* Effect.orDie(path.toFileUrl(logs));
                return layerNoDeps({ ...options, serverLogFolders: [{ url }] }).pipe(Layer.provideMerge([ApplicationCatalog.layer({ identify }), InterfaceMaps.layer({ folder: state })]), Layer.provide(DarwinHost.layer));
            }),
        ),
    serve: Effect.fnUntraced(
        function* <A, E, R, const Settings extends Parameters<typeof Command.withGlobalFlags>[1] = readonly []>({
            program,
            registrations,
            settings,
            ...server
        }: {
            readonly description: string;
            readonly instructions?: string | undefined;
            readonly registrations: Layer.Layer<A, E, R>;
            readonly settings?: Settings | undefined;
            readonly program?: Readonly<Record<'identifier' | 'version' | 'executable', string>> | undefined;
        }) {
            const { longestSide, keyFrames, rows, logEntries } = yield* AutomationTools.Limits;
            const limits = {
                longestSide: limitSetting('longest-side', longestSide, 'Longest side in pixels of each image a view returns'),
                keyFrames: limitSetting('key-frames', keyFrames, 'Most key frames of a recording that names no number'),
                rows: limitSetting('rows', rows, 'Rows of a collection one read returns'),
                logEntries: limitSetting('log-entries', logEntries, 'Newest log lines and entries of each kind where diagnostics names no limit'),
            };
            const { current } = Context.get(yield* Layer.build(Launchd.layer), Launchd);
            const job = yield* current;
            const { identifier, version, executable } = yield* Effect.fromOption(
                Option.orElse(Option.fromUndefinedOr(program), () => job),
                () => new Cause.NoSuchElementError('no launch agent runs this program, state its identifier, version and executable in program'),
            );
            const exitWindow = Option.map(Option.flatMap(job, Struct.get('exitTimeout')), Duration.divideUnsafe(2));
            return yield* Cli.serve({
                ...server,
                identifier,
                version,
                settings: [...Record.values(limits), ...(settings ?? Array.empty<never>())],
                registrations: registrations.pipe(Layer.provide(Layer.effect(AutomationTools.Limits, Effect.all(limits))), Layer.provideMerge(AutomationClient.layer(executable, Record.getSomes({ forceKillAfter: exitWindow })))),
                ended: AutomationClient.use(Struct.get('ended')),
                address: Option.getOrUndefined(Option.flatMap(job, Struct.get('address'))),
                descriptors: Option.getOrUndefined(Option.map(job, ({ sockets }) => Record.values(sockets).flat())),
                gracefulShutdownTimeout: Option.getOrUndefined(exitWindow),
                configProvider: Option.getOrUndefined(Option.map(job, Struct.get('preferences'))),
                telemetry: NodeTelemetry.layerSystem,
            });
        },
        Effect.scoped,
        Effect.provide([UnifiedLog.layer, KernelStatistics.layer]),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationToolkit };
