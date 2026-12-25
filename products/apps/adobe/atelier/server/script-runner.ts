import { AcrobatScript } from '@rasm/acrobat/script.node';
import { ProductRegistry } from '@rasm/adobe-installation/product-registry';
import type { Target } from '@rasm/automation-tools/target';
import type { Tools } from '@rasm/automation-tools/tools';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite' with { type: 'macro' };
import { AlertSuppression } from '@rasm/illustrator/alert-suppression.es5';
import { InDesignScript } from '@rasm/indesign/script.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { ObjectModelError } from '@rasm/object-model/errors';
import type { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Cache, Context, Data, Duration, Effect, Exit, FileSystem, Function, Option, Order, Path, Record, Schema, Stream, String, Struct, SubscriptionRef } from 'effect';
import type { Tool } from 'effect/ai';
import { Base64 } from 'effect/encoding';
import type { RpcGroup } from 'effect/rpc';
import { Declarations } from '#/declarations';

// --- [VALUES] --------------------------------------------------------------------------

const HOST = await bundleScript('@rasm/extendscript/host.es5', 'host');
const DIALOGS = await bundleScript('@rasm/acrobat/suppress-dialogs.es5', 'dialogs');
const POLYFILLS = await bundleScript(['es5-shim', 'es5-shim/es5-sham.js']);
const PLUGIN = { engine: UxpManifest.engine, offset: 0, program: Function.identity<string> };
const ACROBAT = AcrobatScript.envelope({ host: HOST, dialogs: DIALOGS });
const INDESIGN = InDesignScript.envelope({ host: HOST });
const EXTENDSCRIPT = ExtendScript.envelope({ host: HOST, polyfills: POLYFILLS });
const EXTENDSCRIPTS: Record.ReadonlyRecord<string, typeof EXTENDSCRIPT> = { [UxpManifest.hosts.AI.product]: ExtendScript.envelope({ host: HOST, polyfills: POLYFILLS, around: AlertSuppression.around }) };

// --- [TYPES] ---------------------------------------------------------------------------

type EvaluationPeer = Peer<RpcGroup.Rpcs<typeof UxpPeer.Evaluate>, UxpPeer>;
type Route = Data.TaggedEnum<{ Linked: { readonly peer: EvaluationPeer }; Unlinked: object; Script: { readonly script: typeof ACROBAT | typeof INDESIGN | typeof EXTENDSCRIPT; readonly given: Record.ReadonlyRecord<string, Schema.Json> } }>;

const Route = Data.taggedEnum<Route>();
const ResultJson = Schema.toCodecJson(UxpPeer.Evaluated);

// --- [OPERATIONS] ----------------------------------------------------------------------

const bodyLine = (line: number) => Option.liftPredicate(line - 1, (at) => at > 0);
const reline = (line: (at: number) => Option.Option<number>) => (error: ObjectModelError) => ObjectModelError.fields.reason.matchOrElse(error.reason, { Thrown: ({ line: at }) => ObjectModelError.thrown(error.subject, Option.flatMap(at, line))(error.cause) }, () => error);

const makeScriptRunner = Effect.fnUntraced(function* (links: { readonly peers: Effect.Effect<readonly EvaluationPeer[]>; readonly changes: Stream.Stream<readonly EvaluationPeer[]> }, identifier: string) {
    const [server, declarations, platform] = yield* Effect.all([AutomationClient, Declarations, Effect.map(Effect.context<FileSystem.FileSystem | Path.Path>(), Context.pick(FileSystem.FileSystem, Path.Path))]);
    const dictionaries = yield* Cache.makeWith(({ href }: { readonly href: string; readonly version: Option.Option<string> }) => server.dictionary({ url: new URL(href) }), { capacity: 128, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
    return Effect.fnUntraced(function* ({ row, live }: Pick<Effect.Success<typeof Target.current>, 'row' | 'live'>, code: string) {
        const [peers, { returnEarly }] = yield* Effect.all([links.peers, ToolCall]);
        const serving = (peer: EvaluationPeer) => UxpPeer.runsIn(row)(peer.identity) && peer.serves(UxpPeer.Evaluate);
        const found = yield* Option.match(Array.findFirst(peers, serving), {
            onNone: Effect.fnUntraced(function* () {
                const app = Array.findFirst(Struct.keys(UxpManifest.hosts), (key) => UxpManifest.hosts[key].product === row.product);
                const listed = yield* Effect.updateContext(app.pipe(Option.map(UxpPackage.listInstalled), Effect.transposeOption), (current: Context.Context<never>) => Context.merge(platform, current));
                const plugged = Option.getOrElse(listed, Array.empty)
                    .filter(({ pluginId, status }) => pluginId.startsWith(`${identifier}.`) && status === 'enabled')
                    .some(({ hostMinVersion }) => hostMinVersion !== undefined && Option.exists(row.version, Order.isGreaterThanOrEqualTo(ProductRegistry.VersionOrder)(hostMinVersion)));
                const stated = yield* row.product === UxpManifest.hosts.ID.product || !plugged ? dictionaries.pipe(Cache.get({ href: row.url.href, version: Option.firstSomeOf([row.build, row.version]) }), Effect.asSome) : Effect.succeedNone;
                const command = Option.flatMap(stated, ({ script }) => script);
                const commands = Option.toArray(stated).flatMap(({ command: entries }) => entries.map(Struct.get('name')));
                const spoken = Option.flatMap(command, ({ parameters }) => Array.findFirst(parameters, ({ enumerators }) => Array.contains(enumerators.map(Struct.get('code')), InDesignScript.language)));
                return yield* Effect.fromOption(
                    Option.firstSomeOf([
                        Option.map(spoken, ({ name }) => Route.Script({ script: INDESIGN, given: { [name]: { _tag: 'enumerator', name: InDesignScript.language } } })),
                        plugged ? Option.some(Route.Unlinked()) : Option.none(),
                        Option.zipWith(stated, command, ({ suite }) => Route.Script({ script: Array.contains(suite.map(Struct.get('code')), AcrobatScript.suite) ? ACROBAT : Option.getOrElse(Record.get(EXTENDSCRIPTS, row.product), () => EXTENDSCRIPT), given: {} })),
                    ]),
                    () => SearchError.of({ subject: `linked plugin or script command in the dictionary of ${row.name}`, candidates: commands }),
                );
            }),
            onSome: (peer) => Effect.succeed(Route.Linked({ peer })),
        });
        const { engine, offset, program: toProgram } = found._tag === 'Script' ? found.script : PLUGIN;
        const program = toProgram(UxpPeer.wrapBody(code, { awaits: found._tag !== 'Script' }));
        yield* declarations.check(row, program, bodyLine);
        const { code: lowered, map, origin } = yield* Effect.mapError(ExtendScript.lower(program, { filename: 'body.ts', engine }), reline(bodyLine));
        const label = `Run ${Array.findFirst(String.linesIterator(code), String.hasNonWhitespace).pipe(Option.match({ onNone: () => 'script', onSome: String.trim }))}`;
        const evaluate = (peer: EvaluationPeer) => peer.client.evaluate({ code: `${lowered}\n//# sourceMappingURL=data:application/json;base64,${Base64.encode(map)}`, label });
        const exited = SubscriptionRef.changes(server.running).pipe(
            Stream.filter((rows) => !Record.has(Instance.running(rows), live.instance)),
            Stream.runHead,
            Effect.andThen(ObjectModelError.unavailable(`linked plugin of ${row.name}`)()),
        );
        const awaited = links.changes.pipe(Stream.flattenIterable, Stream.filter(serving), Stream.runHead, Effect.flatMap(Effect.fromOption(ObjectModelError.unavailable(`linked plugin of ${row.name}`))));
        const sent: Effect.Effect<Tool.Success<typeof Tools.execute_script>, ObjectModelError | Error> = Route.$match(found, {
            Linked: ({ peer }) => evaluate(peer),
            Unlinked: ({ _tag }) => Stream.succeed({ application: row.name, route: _tag }).pipe(returnEarly, Effect.andThen(awaited), Effect.raceFirst(exited), Effect.flatMap(evaluate)),
            Script: Effect.fnUntraced(function* ({ script, given }) {
                const { reply, written, released } = yield* server.execute({ instance: live.instance, arguments: { direct: script.wrap(lowered, label), ...given } });
                const answered = yield* Effect.flatMap(Schema.decodeUnknownEffect(Schema.String)(reply), ExtendScript.decode(ResultJson, label)).pipe(Effect.catchTag('SchemaError', ObjectModelError.refused(`${row.name} script reply`)));
                return { ...answered, written, ...(released !== undefined && { released }) };
            }),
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
