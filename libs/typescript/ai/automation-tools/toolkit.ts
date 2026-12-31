import { DarwinHost } from '@rasm/darwin/host';
import { Launchd } from '@rasm/darwin/launchd';
import { KernelStatistics } from '@rasm/darwin/telemetry/kernel-statistics';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { AutomationClient } from '@rasm/macos-automation/client';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { Cli } from '@rasm/mcp/cli.node';
import { Handle } from '@rasm/mcp/handle';
import { Server } from '@rasm/mcp/server';
import { NodeTelemetry } from '@rasm/telemetry/telemetry.node';
import { Array, Cause, Context, Duration, Effect, HashMap, Layer, Option, Path, Record, Schema, Struct } from 'effect';
import { type Tool, Toolkit } from 'effect/ai';
import { type Command, Flag } from 'effect/cli';
import { SecureRandom } from 'effect/crypto';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { act } from '#/handlers/act';
import { applications } from '#/handlers/applications';
import { inspect } from '#/handlers/inspect';
import { view } from '#/handlers/view';
import { notices } from '#/notices';
import { ShownImages } from '#/shown-images';
import { skillResource } from '#/skill-resource';
import { Target } from '#/target';
import { TargetState } from '#/target-state';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Tools = (typeof AutomationTools)['tools'];
interface Script {
    readonly description: string;
    readonly run: (target: ApplicationInterface, code: string, within?: Duration.Duration) => Effect.Effect<Tool.Success<Tools['execute_script']>, Error, AutomationClient>;
}
interface Options extends NonNullable<Parameters<typeof Target.make>[0]>, Omit<Parameters<typeof inspect>[0], 'serverLogFolders'> {
    readonly tools?: readonly (keyof Tools)[] | undefined;
    readonly descriptions?: Readonly<Partial<Record<Exclude<keyof Tools, 'execute_script'>, string>>> | undefined;
    readonly script?: Script | undefined;
    readonly render?: Parameters<typeof view>[0];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const withServices = <P, A, E, R>(run: (parameters: P) => Effect.Effect<A, E, R | Handle>) => {
    const issuing = Effect.fnUntraced(function* (parameters: P) {
        const { selected } = yield* Handle.use((handle) => handle.get(TargetState.Current));
        return yield* Effect.tap(run(parameters), (result) => ApplicationInterface.issue(result, { owner: Option.map(selected, Struct.get('instance')) }));
    });
    return Effect.map(Effect.context<R | AutomationClient>(), (services) => (parameters: P) => Effect.updateContext(issuing(parameters), (request: Context.Context<Handle>) => Context.merge(services, request)));
};

const clipboard = Effect.fnUntraced(function* () {
    const [client, { current, hostState }, { longestSide }] = yield* Effect.all([AutomationClient, Target, AutomationTools.Limits]);
    const target = yield* current;
    const pasteboard = yield* client.pasteboard({ content: true });
    yield* pasteboard.content?._tag === 'image' ? Effect.flatMap(client.scale({ image: pasteboard.content.data, longestSide }), ({ png }) => ShownImages.add(png)) : Effect.void;
    const refs = yield* target.intern([pasteboard.locator]);
    const ref = yield* Effect.fromOption(HashMap.get(refs, pasteboard.locator), () => AutomationToolsError.of({ _tag: 'NotInterned' }, AutomationTools.tools.clipboard.name));
    yield* ApplicationInterface.issue({ instance: target.watched.instance, ref }, { clipboard: pasteboard.locator });
    return { clipboard: { ...pasteboard, ref }, ...(yield* hostState([target.watched.instance])) };
}, Effect.scoped);
const executeScript = (run: Script['run']) =>
    Effect.fnUntraced(function* ({ code, within }: Tool.Parameters<Tools['execute_script']>) {
        const { current, returnEarly } = yield* Target;
        const target = yield* current;
        yield* returnEarly(target.application, target.watched.instance);
        return yield* run(target, code, within);
    }, Effect.scoped);
const scriptCommand: Script = {
    description: 'code is the direct parameter of the script command in the target dictionary',
    run: Effect.fnUntraced(function* ({ watched }, code, within) {
        const client = yield* AutomationClient;
        const { reply, ...execution } = yield* client.execute({ instance: watched.instance, arguments: { direct: code }, ...Record.getSomes({ within: Option.fromUndefinedOr(within) }) });
        return { result: Option.some(reply), ...execution };
    }),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Limit = Schema.Int.check(Schema.isGreaterThan(0));
const limitSetting = <const Name extends string>(name: Name, fallback: number, description: string) => Cli.setting(name, { base: Flag.Int, schema: Limit, fallback }, description);

const layerNoDeps = ({ tools = Struct.keys(AutomationTools.tools), descriptions, script = scriptCommand, render, source, logFolders, serverLogFolders }: Options & Pick<Parameters<typeof inspect>[0], 'serverLogFolders'> = {}) => {
    const offered = { ...AutomationTools.tools, ...(render === undefined && { view: AutomationTools.viewWithoutObjects }) };
    const toolkit = Toolkit.make(...tools.map((name) => offered[name]));
    const handlers = Effect.all({ applications: withServices(applications), view: withServices(view(render)), inspect: withServices(inspect({ logFolders, serverLogFolders })), clipboard: withServices(clipboard), act: withServices(act), execute_script: withServices(executeScript(script.run)) });
    return Server.toolkit(toolkit, { descriptions: { ...descriptions, execute_script: script.description } }).pipe(Layer.provide(AutomationTools.toLayer(handlers)), Layer.merge(notices), Layer.merge(skillResource), Layer.provideMerge(Target.layer({ source })), Layer.provide(SecureRandom.layerWebCrypto));
};

const AutomationToolkit = {
    layerNoDeps,
    layer: <R = never>({ identify, ...options }: Options & NonNullable<Parameters<typeof ApplicationCatalog.layer<Error, R>>[0]> = {}): Layer.Layer<
        Target | ApplicationCatalog | InterfaceMaps,
        Layer.Error<typeof DarwinHost.layer> | Layer.Error<ReturnType<typeof layerNoDeps>> | Layer.Error<ReturnType<typeof InterfaceMaps.layer>>,
        Cli | Path.Path | Layer.Services<ReturnType<typeof ApplicationCatalog.layer<Error, R>>> | Layer.Services<ReturnType<typeof InterfaceMaps.layer>> | Exclude<Layer.Services<ReturnType<typeof layerNoDeps>>, ApplicationCatalog | InterfaceMaps | DarwinHost>
    > =>
        Layer.unwrap(
            Effect.gen(function* () {
                const [{ logs, state }, path] = yield* Effect.all([Cli, Path.Path]);
                const url = yield* Effect.orDie(path.toFileUrl(logs));
                return layerNoDeps({ ...options, serverLogFolders: [{ url }] }).pipe(Layer.provideMerge([ApplicationCatalog.layer({ identify }), InterfaceMaps.layer({ folder: state })]), Layer.provide(DarwinHost.layer));
            }),
        ),
    serve: Effect.fnUntraced(function* <A, E, R, const Settings extends Parameters<typeof Command.withGlobalFlags>[1] = readonly []>({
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
            logEntries: limitSetting('log-entries', logEntries, 'Newest log lines and entries of each kind when inspect requests diagnostics without a limit'),
        };
        const { current } = Context.get(yield* Layer.build(Launchd.layer), Launchd);
        const job = yield* current;
        const { identifier, version, executable } = yield* Effect.fromOption(
            Option.orElse(Option.fromUndefinedOr(program), () => job),
            () => new Cause.NoSuchElementError('no launch agent runs this program, state its identifier, version and executable in program'),
        );
        const exitWindow = Option.map(Option.flatMap(job, Struct.get('exitTimeout')), Duration.divideUnsafe(2));
        const listener = Option.flatMap(job, ({ sockets }) => Array.findFirst(Record.values(sockets), ({ address }) => Option.isSome(address)));
        return yield* Cli.serve({
            ...server,
            identifier,
            version,
            settings: [...Record.values(limits), ...(settings ?? Array.empty<never>())],
            registrations: registrations.pipe(Layer.provide(Layer.effect(AutomationTools.Limits, Effect.all(limits))), Layer.provideMerge(AutomationClient.layer(executable, Record.getSomes({ forceKillAfter: exitWindow })))),
            ended: AutomationClient.use(Struct.get('ended')),
            address: Option.getOrUndefined(Option.flatMap(listener, Struct.get('address'))),
            activate: Option.getOrUndefined(Option.map(listener, Struct.get('activate'))),
            gracefulShutdownTimeout: Option.getOrUndefined(exitWindow),
            configProvider: Option.getOrUndefined(Option.map(job, Struct.get('preferences'))),
            telemetry: (options) => NodeTelemetry.layerSystem(options).pipe(Layer.provide([UnifiedLog.layer, KernelStatistics.layer])),
        });
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationToolkit };
