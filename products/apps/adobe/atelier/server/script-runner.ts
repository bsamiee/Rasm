import { AcrobatEnvelope } from '@rasm/acrobat/envelope';
import { ProductRegistry } from '@rasm/adobe-installation/product-registry';
import type { Target } from '@rasm/automation-tools/target';
import { Completion } from '@rasm/extendscript/completion';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite' with { type: 'macro' };
import { AlertSuppression } from '@rasm/illustrator/scripting/alert-suppression.es5';
import { DoScriptEnvelope } from '@rasm/indesign/scripting/do-script';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { ObjectModelError } from '@rasm/object-model/errors';
import type { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Cache, Context, Data, Duration, Effect, Exit, FileSystem, Match, Option, Order, Path, pipe, Record, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { Base64 } from 'effect/encoding';
import type { RpcGroup } from 'effect/rpc';
import { Declarations } from '#/declarations';

// --- [TYPES] ---------------------------------------------------------------------------

type EvaluationPeer = Peer<RpcGroup.Rpcs<typeof UxpPeer.Evaluate>, UxpPeer>;
type Route = Data.TaggedEnum<{
    Linked: { readonly peer: EvaluationPeer };
    Unlinked: object;
    Uxp: { readonly parameter: string; readonly script: typeof DoScriptEnvelope };
    Acrobat: object;
    Script: { readonly around: Option.Option<string> };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const UXP: Record.ReadonlyRecord<string, typeof DoScriptEnvelope> = { [UxpManifest.hosts.ID.product]: DoScriptEnvelope };
const EXTENDSCRIPT: Record.ReadonlyRecord<string, typeof AlertSuppression> = { [UxpManifest.hosts.AI.product]: AlertSuppression };
const HOST = await bundleScript('@rasm/extendscript/host.es5', 'host');
const DIALOGS = await bundleScript('@rasm/acrobat/suppress-dialogs.es5', 'dialogs');
const SHIM = await bundleScript('es5-shim');
const SHAM = await bundleScript('es5-shim/es5-sham.js');

// --- [MODELS] --------------------------------------------------------------------------

const Route = Data.taggedEnum<Route>();
const ResultJson = Schema.toCodecJson(UxpPeer.Evaluate.Result);

const decodeCompletion = Schema.decodeUnknownEffect(Completion.UriComponent);

// --- [OPERATIONS] ----------------------------------------------------------------------

const bodyLine = (line: number) => Option.liftPredicate(line - 1, (at) => at > 0);
const reline = (line: (at: number) => Option.Option<number>) => (error: ObjectModelError) => ObjectModelError.fields.reason.matchOrElse(error.reason, { Thrown: ({ line: at }) => ObjectModelError.thrown(error.subject, Option.flatMap(at, line))(error.cause) }, () => error);

// --- [COMPOSITION] ---------------------------------------------------------------------

const makeScriptRunner = Effect.fnUntraced(function* (links: { readonly peers: Effect.Effect<readonly EvaluationPeer[]>; readonly changes: Stream.Stream<readonly EvaluationPeer[]> }, identifier: string) {
    const [server, declarations, platform] = yield* Effect.all([AutomationClient, Declarations, Effect.map(Effect.context<FileSystem.FileSystem | Path.Path>(), Context.pick(FileSystem.FileSystem, Path.Path))]);
    const dictionaries = yield* Cache.makeWith(({ href }: { readonly href: string; readonly version: Option.Option<string> }) => server.dictionary({ url: new URL(href) }), { capacity: 128, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
    return Effect.fnUntraced(function* ({ row, live }: Effect.Success<typeof Target.current>, code: string) {
        const [peers, { returnEarly }] = yield* Effect.all([links.peers, ToolCall]);
        const serving = (peer: EvaluationPeer) => UxpPeer.runsIn(row)(peer.identity) && peer.serves(UxpPeer.Evaluate);
        const found = yield* Option.match(Array.findFirst(peers, serving), {
            onNone: Effect.fnUntraced(function* () {
                const app = Array.findFirst(Struct.keys(UxpManifest.hosts), (key) => UxpManifest.hosts[key].product === row.product);
                const listed = yield* Effect.updateContext(app.pipe(Option.map(UxpPackage.listInstalled), Effect.transposeOption), (current: Context.Context<never>) => Context.merge(platform, current));
                const plugged = Option.getOrElse(listed, Array.empty)
                    .filter(({ pluginId, status }) => pluginId.startsWith(`${identifier}.`) && status === 'enabled')
                    .some(({ hostMinVersion }) => hostMinVersion !== undefined && Option.exists(row.version, Order.isGreaterThanOrEqualTo(ProductRegistry.VersionOrder)(hostMinVersion)));
                const uxp = Record.get(UXP, row.product);
                const stated = yield* Option.isSome(uxp) || !plugged ? Effect.asSome(dictionaries.pipe(Cache.get({ href: row.url.href, version: Option.firstSomeOf([row.build, row.version]) }))) : Effect.succeedNone;
                const command = Option.flatMap(stated, ({ script }) => script);
                const parameters = Option.toArray(command).flatMap(Struct.get('parameters'));
                const commands = Option.toArray(stated).flatMap(({ command: entries }) => entries.map(Struct.get('name')));
                const around = Option.map(Record.get(EXTENDSCRIPT, row.product), Struct.get('around'));
                const scripted = Option.flatMap(stated, ({ suite }) => Option.as(command, Array.contains(suite.map(Struct.get('code')), AcrobatEnvelope.suite) ? Route.Acrobat() : Route.Script({ around })));
                return yield* Effect.fromOption(
                    pipe(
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
                    ),
                    () => SearchError.of({ subject: `linked plugin or script command in the dictionary of ${row.name}`, candidates: commands }),
                );
            }),
            onSome: (peer) => Effect.succeed(Route.Linked({ peer })),
        });
        const { program, engine, offset } = Match.value(found).pipe(
            Match.tag('Uxp', ({ script }) => ({ program: UxpPeer.Evaluate.wrapBody(code, false), engine: { targets: UxpManifest.engine }, offset: script.offset })),
            Match.tag('Acrobat', () => ({ program: AcrobatEnvelope.program(UxpPeer.Evaluate.wrapBody(code, false)), engine: { targets: AcrobatEnvelope.engine }, offset: AcrobatEnvelope.offset })),
            Match.tag('Script', ({ around }) => ({ program: ExtendScript.program(UxpPeer.Evaluate.wrapBody(code, false), Option.getOrUndefined(around)), engine: undefined, offset: ExtendScript.offset })),
            Match.orElse(() => ({ program: UxpPeer.Evaluate.wrapBody(code, true), engine: { targets: UxpManifest.engine }, offset: 0 })),
        );
        yield* declarations.check(row, program, bodyLine);
        const { code: lowered, map, origin } = yield* Effect.mapError(ExtendScript.lower(program, 'body.ts', engine), reline(bodyLine));
        const label = UxpPeer.Evaluate.formatLabel(code);
        const execute = Effect.fnUntraced(function* (given: Record.ReadonlyRecord<string, Schema.Json>) {
            const { reply, written, released } = yield* server.execute({ instance: live.instance, arguments: given });
            const completion = yield* Effect.mapError(decodeCompletion(reply), ObjectModelError.refused(`${row.name} script reply`));
            return { ...(yield* Completion.decode(ResultJson, label)(completion)), written, ...(released === undefined ? {} : { released }) };
        });
        const evaluate = (peer: EvaluationPeer) => peer.client.evaluate({ code: `${lowered}\n//# sourceMappingURL=data:application/json;base64,${Base64.encode(map)}`, label });
        const exited = SubscriptionRef.changes(server.running).pipe(
            Stream.filter((rows) => !Record.has(Instance.running(rows), live.instance)),
            Stream.runHead,
            Effect.andThen(ObjectModelError.unavailable(`linked plugin of ${row.name}`)()),
        );
        const awaited = links.changes.pipe(Stream.flatMap(Stream.fromIterable), Stream.filter(serving), Stream.runHead, Effect.flatMap(Effect.fromOption(ObjectModelError.unavailable(`linked plugin of ${row.name}`))));
        const sent: Effect.Effect<Effect.Success<ReturnType<typeof evaluate> | ReturnType<typeof execute>>, ObjectModelError | Error> = Route.$match(found, {
            Linked: ({ peer }) => evaluate(peer),
            Unlinked: ({ _tag }) => Stream.succeed({ application: row.name, route: _tag }).pipe(returnEarly, Effect.andThen(awaited), Effect.raceFirst(exited), Effect.flatMap(evaluate)),
            Uxp: ({ parameter, script }) => execute({ direct: script.wrap(lowered, HOST, label), [parameter]: { _tag: 'enumerator', name: script.language } }),
            Acrobat: () => execute({ direct: AcrobatEnvelope.wrap(lowered, HOST, DIALOGS) }),
            Script: () => execute({ direct: ExtendScript.wrap(lowered, { host: HOST, shim: SHIM, sham: SHAM }) }),
        });
        return yield* Effect.catchTag(
            sent,
            'ObjectModelError',
            reline((line) => Option.flatMap(origin(line - offset), bodyLine)),
        );
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeScriptRunner };
