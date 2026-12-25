import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import type { AdobeProduct } from '@rasm/adobe-installation/product';
import type { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { ExtendScript } from '@rasm/extendscript/script';
import type { ScriptEngine } from '@rasm/extendscript/script-engine';
import { UxpScript } from '@rasm/extendscript/uxp-script';
import { AutomationClient } from '@rasm/macos-automation/client';
import { ToolCall } from '@rasm/mcp/tool-call';
import { ObjectModelError } from '@rasm/object-model/errors';
import type { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Cache, Context, Data, Duration, Effect, Equal, Exit, FileSystem, Function, Option, Order, Path, Record, Result, Schema, Stream, Struct } from 'effect';
import type { RpcGroup } from 'effect/rpc';
import { Declarations } from '#/declarations';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPTS = Record.filterMap(products, ({ script }: AdobeProduct) => Result.fromNullishOr(script, Function.constVoid));
const EXTENDSCRIPT = { engine: new ExtendScript(), language: 'JSLg' };

// --- [TYPES] ---------------------------------------------------------------------------

type EvaluationPeer = Peer<RpcGroup.Rpcs<typeof UxpPeer.Evaluate>, UxpPeer>;
type Route = Data.TaggedEnum<{ Linked: { readonly peer: EvaluationPeer }; Unlinked: object; Script: { readonly engine: ScriptEngine; readonly given: Record.ReadonlyRecord<string, Schema.Json> } }>;

const Route = Data.taggedEnum<Route>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeScriptRunner = Effect.fnUntraced(function* (links: { readonly current: Effect.Effect<readonly EvaluationPeer[]>; readonly changes: Stream.Stream<readonly EvaluationPeer[]> }, identifier: string) {
    const [server, declarations, platform] = yield* Effect.all([AutomationClient, Declarations, Effect.map(Effect.context<FileSystem.FileSystem | Path.Path>(), Context.pick(FileSystem.FileSystem, Path.Path))]);
    const dictionaries = yield* Cache.makeWith(({ href }: { readonly href: string; readonly version: Option.Option<string> }) => server.dictionary({ url: new URL(href) }), { capacity: 128, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
    return Effect.fnUntraced(function* ({ application, watched }: ApplicationInterface, code: string) {
        const [peers, { returnEarly }] = yield* Effect.all([links.current, ToolCall]);
        const serving = (peer: EvaluationPeer) => UxpPeer.runsIn(application)(peer.identity) && peer.serves(UxpPeer.Evaluate);
        const found = yield* Option.match(Array.findFirst(peers, serving), {
            onNone: Effect.fnUntraced(function* () {
                const app = Array.findFirst(Struct.keys(UxpManifest.hosts), (key) => UxpManifest.hosts[key].product === application.product);
                const listed = yield* Effect.updateContext(app.pipe(Option.map(UxpPackage.listInstalled), Effect.transposeOption), (current: Context.Context<never>) => Context.merge(platform, current));
                const plugged = Option.getOrElse(listed, Array.empty)
                    .filter(({ pluginId, status }) => pluginId.startsWith(`${identifier}.`) && status === 'enabled')
                    .some(({ hostMinVersion }) => hostMinVersion !== undefined && Option.exists(application.version, Order.isGreaterThanOrEqualTo(AdobeInstallation.VersionOrder)(hostMinVersion)));
                const stated = yield* Option.exists(Record.get(SCRIPTS, application.product), ({ language }) => language !== undefined) || !plugged ? dictionaries.pipe(Cache.get({ href: application.url.href, version: Option.firstSomeOf([application.build, application.version]) }), Effect.asSome) : Effect.succeedNone;
                const command = Option.flatMap(stated, ({ script }) => script);
                const commands = Option.toArray(stated).flatMap(({ command: entries }) => entries.map(Struct.get('name')));
                const languages = Option.toArray(command).flatMap(({ parameters }) => parameters.flatMap(({ name, enumerators }) => enumerators.map((term) => [name, term.code] as const)));
                const languageRoute = Array.findFirst([...Record.values(SCRIPTS), EXTENDSCRIPT], ({ engine, language }) =>
                    Option.map(
                        Array.findFirst(languages, ([, offered]) => offered === language),
                        ([name, offered]) => Route.Script({ engine, given: { [name]: { _tag: 'enumerator', name: offered } } }),
                    ),
                );
                return yield* Effect.fromOption(
                    Option.firstSomeOf([
                        languageRoute,
                        plugged ? Option.some(Route.Unlinked()) : Option.none(),
                        Option.zipWith(stated, command, ({ suite }) =>
                            Route.Script({
                                engine: Array.findFirst(Record.values(SCRIPTS), (script) => suite.some((held) => held.code === script.suite)).pipe(
                                    Option.orElse(() => Option.filter(Record.get(SCRIPTS, application.product), ({ language }) => language === undefined)),
                                    Option.getOrElse(() => EXTENDSCRIPT),
                                ).engine,
                                given: {},
                            }),
                        ),
                    ]),
                    SearchError.from({ _tag: 'Missing' }, `linked plugin or script command in the dictionary of ${application.name}`, { candidates: commands }),
                );
            }),
            onSome: (peer) => Effect.succeed(Route.Linked({ peer })),
        });
        const engine = found._tag === 'Script' ? found.engine : UxpScript;
        const script = yield* engine.compile(code);
        yield* Equal.equals(engine.targets, UxpManifest.engine) ? declarations.check(application, script.program) : Effect.void;
        const evaluate = (peer: EvaluationPeer) => Effect.catchTag(peer.client.evaluate({ code: script.source.text, label: script.label }), 'ObjectModelError', (error) => script.locate(error));
        const exited = Effect.andThen(server.exit(watched.instance), ObjectModelError.unavailable(`linked plugin of ${application.name}`)());
        const awaited = links.changes.pipe(Stream.flattenIterable, Stream.filter(serving), Stream.runHead, Effect.flatMap(Effect.fromOption(ObjectModelError.unavailable(`linked plugin of ${application.name}`))));
        return yield* Route.$match(found, {
            Linked: ({ peer }) => evaluate(peer),
            Unlinked: ({ _tag }) => Stream.succeed({ application: application.name, route: _tag }).pipe(returnEarly, Effect.andThen(awaited), Effect.raceFirst(exited), Effect.flatMap(evaluate)),
            Script: Effect.fnUntraced(function* ({ given }) {
                const { reply, written, released } = yield* server.execute({ instance: watched.instance, arguments: { direct: script.source.text, ...given } });
                const result = yield* script
                    .decode(Schema.Json)(reply)
                    .pipe(Effect.catchTag('SchemaError', ObjectModelError.refused(`${application.name} script reply`)));
                return { result, written, ...(released !== undefined && { released }) };
            }),
        });
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeScriptRunner };
