import { AcrobatScript } from '@rasm/acrobat/script.node';
import { ProductRegistry } from '@rasm/adobe-installation/product-registry';
import type { Target } from '@rasm/automation-tools/target';
import { host } from '@rasm/extendscript/host-script';
import { ExtendScript } from '@rasm/extendscript/script';
import { ScriptEngine } from '@rasm/extendscript/script-engine';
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
import { Array, Cache, Context, Data, Duration, Effect, Exit, FileSystem, Option, Order, Path, Record, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { Base64 } from 'effect/encoding';
import type { RpcGroup } from 'effect/rpc';
import { Declarations } from '#/declarations';

// --- [VALUES] --------------------------------------------------------------------------

const LINKED = new ScriptEngine({ engine: UxpManifest.engine, offset: 0, awaits: true, wrap: (lowered, _, map) => `${lowered}\n//# sourceMappingURL=data:application/json;base64,${Base64.encode(map)}` });
const INDESIGN = new ScriptEngine(InDesignScript.envelope({ host }));
const SUITES: Record.ReadonlyRecord<string, ScriptEngine> = { CARO: AcrobatScript };
const PRODUCTS: Record.ReadonlyRecord<string, ScriptEngine> = { [UxpManifest.hosts.AI.product]: new ExtendScript(AlertSuppression) };
const EXTENDSCRIPT = new ExtendScript();

// --- [TYPES] ---------------------------------------------------------------------------

type EvaluationPeer = Peer<RpcGroup.Rpcs<typeof UxpPeer.Evaluate>, UxpPeer>;
type Route = Data.TaggedEnum<{ Linked: { readonly peer: EvaluationPeer }; Unlinked: object; Script: { readonly engine: ScriptEngine; readonly given: Record.ReadonlyRecord<string, Schema.Json> } }>;

const Route = Data.taggedEnum<Route>();

// --- [OPERATIONS] ----------------------------------------------------------------------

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
                        Option.map(spoken, ({ name }) => Route.Script({ engine: INDESIGN, given: { [name]: { _tag: 'enumerator', name: InDesignScript.language } } })),
                        plugged ? Option.some(Route.Unlinked()) : Option.none(),
                        Option.zipWith(stated, command, ({ suite }) =>
                            Route.Script({
                                engine: Option.getOrElse(
                                    Array.findFirst(suite, ({ code: named }) => Record.get(SUITES, named)),
                                    () => PRODUCTS[row.product] ?? EXTENDSCRIPT,
                                ),
                                given: {},
                            }),
                        ),
                    ]),
                    () => SearchError.of({ subject: `linked plugin or script command in the dictionary of ${row.name}`, candidates: commands }),
                );
            }),
            onSome: (peer) => Effect.succeed(Route.Linked({ peer })),
        });
        const script = yield* (found._tag === 'Script' ? found.engine : LINKED).compile(code);
        yield* declarations.check(row, script.program);
        const evaluate = (peer: EvaluationPeer) => Effect.catchTag(peer.client.evaluate({ code: script.source.text, label: script.label }), 'ObjectModelError', (error) => script.locate(error));
        const exited = SubscriptionRef.changes(server.running).pipe(
            Stream.filter((rows) => !Record.has(Instance.running(rows), live.instance)),
            Stream.runHead,
            Effect.andThen(ObjectModelError.unavailable(`linked plugin of ${row.name}`)()),
        );
        const awaited = links.changes.pipe(Stream.flattenIterable, Stream.filter(serving), Stream.runHead, Effect.flatMap(Effect.fromOption(ObjectModelError.unavailable(`linked plugin of ${row.name}`))));
        return yield* Route.$match(found, {
            Linked: ({ peer }) => evaluate(peer),
            Unlinked: ({ _tag }) => Stream.succeed({ application: row.name, route: _tag }).pipe(returnEarly, Effect.andThen(awaited), Effect.raceFirst(exited), Effect.flatMap(evaluate)),
            Script: Effect.fnUntraced(function* ({ given }) {
                const { reply, written, released } = yield* server.execute({ instance: live.instance, arguments: { direct: script.source.text, ...given } });
                const result = yield* script
                    .decode(Schema.Json)(reply)
                    .pipe(Effect.catchTag('SchemaError', ObjectModelError.refused(`${row.name} script reply`)));
                return { result, written, ...(released !== undefined && { released }) };
            }),
        });
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeScriptRunner };
