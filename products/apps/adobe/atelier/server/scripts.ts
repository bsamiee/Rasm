import { AcrobatEnvelope } from '@rasm/acrobat/scripting/envelope.node';
import { ProductRegistry } from '@rasm/adobe-installation/registry.node';
import { Report, Row } from '@rasm/agent-report';
import type { Target } from '@rasm/application-tools/target';
import { Completion } from '@rasm/extendscript/completion';
import { ExtendScriptEnvelope, lower } from '@rasm/extendscript/lowering';
import { bundle } from '@rasm/extendscript/vite' with { type: 'macro' };
import { AlertSuppression } from '@rasm/illustrator/scripting/alerts.es5';
import { DoScriptEnvelope } from '@rasm/indesign/scripting/do-script.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { ToolCall } from '@rasm/mcp/tool-call';
import { HostError } from '@rasm/object-model/host-error';
import type { Peer } from '@rasm/rpc/peer';
import { Unmatched } from '@rasm/search/unmatched';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/packaging';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Cache, Context, Data, Duration, Effect, Exit, FileSystem, Match, Option, Order, Path, pipe, Record, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { Base64 } from 'effect/encoding';
import type { RpcGroup } from 'effect/rpc';
import { Declarations } from '#/declarations';

// --- [TYPES] ---------------------------------------------------------------------------

type Listed = Effect.Success<typeof Target.current>['row'];
type EvaluationPeer = Peer<RpcGroup.Rpcs<typeof UxpPeer.Evaluate>, UxpPeer>;
type Route = Data.TaggedEnum<{
    Linked: { readonly peer: EvaluationPeer };
    Unlinked: object;
    Uxp: { readonly parameter: string; readonly script: typeof DoScriptEnvelope };
    Acrobat: object;
    Script: { readonly around: string };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const UXP: Record.ReadonlyRecord<string, typeof DoScriptEnvelope> = { [UxpManifest.hosts.ID.product]: DoScriptEnvelope };
const EXTENDSCRIPT: Record.ReadonlyRecord<string, typeof AlertSuppression> = { [UxpManifest.hosts.AI.product]: AlertSuppression };
const HOST = await bundle('@rasm/extendscript/host', 'host');
const DIALOGS = await bundle('@rasm/acrobat/scripting/dialogs.es5', 'dialogs');
const SHIM = await bundle('es5-shim', 'shim');
const SHAM = await bundle('es5-shim/es5-sham.js', 'sham');

// --- [MODELS] --------------------------------------------------------------------------

const Route = Data.taggedEnum<Route>();
const Reply = Schema.StringFromUriComponent.pipe(Schema.decodeTo(Schema.fromJsonString(Completion)));
const ResultJson = Schema.toCodecJson(UxpPeer.Evaluate.Result);

// --- [OPERATIONS] ----------------------------------------------------------------------

const bodyLine = (line: number) => Option.liftPredicate(line - 1, (at) => at > 0);
const reline = (line: (at: number) => Option.Option<number>) => (error: HostError) => HostError.fields.reason.matchOrElse(error.reason, { Thrown: ({ line: at }) => HostError.thrown(error.subject, Option.flatMap(at, line))(error.cause) }, () => error);

// --- [COMPOSITION] ---------------------------------------------------------------------

const scripts = Effect.fnUntraced(function* (links: { readonly peers: Effect.Effect<readonly EvaluationPeer[]>; readonly changes: Stream.Stream<readonly EvaluationPeer[]> }, identifier: string) {
    const [server, declarations, platform] = yield* Effect.all([AutomationClient, Declarations, Effect.map(Effect.context<FileSystem.FileSystem | Path.Path>(), Context.pick(FileSystem.FileSystem, Path.Path))]);
    const dictionaries = yield* Cache.makeWith(({ url }: Listed) => server.dictionary({ url }), { capacity: Number.POSITIVE_INFINITY, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
    const route = Effect.fnUntraced(function* (row: Listed) {
        const app = Array.findFirst(Struct.keys(UxpManifest.hosts), (key) => UxpManifest.hosts[key].pluginsInfo && UxpManifest.hosts[key].product === row.product);
        const listed = yield* Effect.updateContext(Effect.transposeOption(Option.map(app, UxpPackage.installed)), (current: Context.Context<never>) => Context.merge(platform, current));
        const plugged = Option.getOrElse(listed, Array.empty)
            .filter(({ pluginId, status }) => pluginId.startsWith(`${identifier}.`) && status === 'enabled')
            .some(({ hostMinVersion }) => hostMinVersion !== undefined && Option.exists(row.version, Order.isGreaterThanOrEqualTo(ProductRegistry.VersionOrder)(hostMinVersion)));
        const uxp = Record.get(UXP, row.product);
        const stated = yield* Effect.when(Cache.get(dictionaries, row), Effect.succeed(Option.isSome(uxp) || !plugged));
        const command = Option.flatMap(stated, ({ script }) => script);
        const parameters = Option.toArray(command).flatMap(({ parameters: held }) => held);
        const commands = Option.toArray(stated).flatMap(({ command: held }) => held.map(Struct.get('name')));
        const around = Option.match(Record.get(EXTENDSCRIPT, row.product), { onNone: () => ExtendScriptEnvelope.around, onSome: (script) => script.around });
        const scripted = Option.flatMap(stated, ({ suite }) => Option.as(command, Array.contains(suite.map(Struct.get('code')), AcrobatEnvelope.suite) ? Route.Acrobat() : Route.Script({ around })));
        const found = pipe(
            Option.match(uxp, {
                onNone: Option.none,
                onSome: (script) =>
                    Option.map(
                        Array.findFirst(parameters, ({ enumerators }) => Array.contains(enumerators.map(Struct.get('code')), script.language)),
                        ({ name }) => Route.Uxp({ parameter: name, script }),
                    ),
            }),
            Option.orElse(() => (plugged ? Option.some(Route.Unlinked()) : Option.none())),
            Option.orElse(() => scripted),
        );
        return yield* Effect.fromOption(found, () => Unmatched.of({ subject: `linked plugin or script command in the dictionary of ${row.name}`, candidates: commands }));
    });
    return {
        run: Effect.fnUntraced(function* ({ row, live }: Effect.Success<typeof Target.current>, code: string) {
            const [peers, { returnEarly }] = yield* Effect.all([links.peers, ToolCall]);
            const serving = (peer: EvaluationPeer) => UxpPeer.runsIn(row)(peer.identity) && peer.serves(UxpPeer.Evaluate);
            const found = yield* Option.match(Array.findFirst(peers, serving), { onNone: () => route(row), onSome: (peer) => Effect.succeed(Route.Linked({ peer })) });
            const { program, engine, offset } = Match.value(found).pipe(
                Match.tag('Uxp', ({ script }) => ({ program: UxpPeer.Evaluate.wrapBody(code, false), engine: { targets: UxpManifest.engine }, offset: script.offset })),
                Match.tag('Acrobat', () => ({ program: AcrobatEnvelope.program(UxpPeer.Evaluate.wrapBody(code, false)), engine: { targets: AcrobatEnvelope.engine }, offset: AcrobatEnvelope.offset })),
                Match.tag('Script', ({ around }) => ({ program: ExtendScriptEnvelope.program(UxpPeer.Evaluate.wrapBody(code, false), around), engine: ExtendScriptEnvelope.engine, offset: ExtendScriptEnvelope.offset })),
                Match.orElse(() => ({ program: UxpPeer.Evaluate.wrapBody(code, true), engine: { targets: UxpManifest.engine }, offset: 0 })),
            );
            yield* declarations.check(row, program, bodyLine);
            const { code: lowered, map, origin } = yield* Effect.mapError(lower(program, 'body.ts', engine), reline(bodyLine));
            const label = UxpPeer.Evaluate.formatLabel(code);
            const execute = Effect.fnUntraced(function* (given: Record.ReadonlyRecord<string, Schema.Json>) {
                const { reply, written, released } = yield* server.execute({ instance: live.instance, arguments: given });
                const completion = yield* Effect.mapError(Schema.decodeUnknownEffect(Reply)(reply), HostError.refused(`${row.name} script reply`));
                return { ...(yield* Completion.decode(ResultJson, label)(completion)), written, ...(released === undefined ? {} : { released }) };
            });
            const evaluate = (peer: EvaluationPeer) => peer.client.evaluate({ code: `${lowered}\n//# sourceMappingURL=data:application/json;base64,${Base64.encode(map)}`, label });
            const exited = SubscriptionRef.changes(server.running).pipe(
                Stream.filter((rows) => !Record.has(Instance.running(rows), live.instance)),
                Stream.runHead,
                Effect.andThen(HostError.of({ _tag: 'Unavailable' }, `linked plugin of ${row.name}`)()),
            );
            const awaited = links.changes.pipe(Stream.flatMap(Stream.fromIterable), Stream.filter(serving), Stream.runHead, Effect.flatMap(Effect.fromOption(() => HostError.of({ _tag: 'Unavailable' }, `linked plugin of ${row.name}`)())));
            const sent: Effect.Effect<Effect.Success<ReturnType<typeof evaluate> | ReturnType<typeof execute>>, HostError | Error> = Route.$match(found, {
                Linked: ({ peer }) => evaluate(peer),
                Unlinked: () => new Report({ rows: [new Row({ head: [row.name, 'plugin'], value: 'unlinked', facts: ['script pending'] })] }).pipe(Report.text, Stream.succeed, returnEarly, Effect.andThen(awaited), Effect.raceFirst(exited), Effect.flatMap(evaluate)),
                Uxp: ({ parameter, script }) => execute({ direct: script.wrap(lowered, HOST, label), [parameter]: { _tag: 'enumerator', name: script.language } }),
                Acrobat: () => execute({ direct: AcrobatEnvelope.wrap(lowered, HOST, DIALOGS) }),
                Script: () => execute({ direct: ExtendScriptEnvelope.wrap(lowered, HOST, SHIM, SHAM) }),
            });
            return yield* Effect.catchTag(
                sent,
                'HostError',
                reline((line) => Option.flatMap(origin(line - offset), bodyLine)),
            );
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { scripts };
