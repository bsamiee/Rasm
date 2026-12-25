import type { AdobeProduct } from '@rasm/adobe-installation/product';
import type { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { ExtendScript } from '@rasm/extendscript/script';
import { ScriptCompiler } from '@rasm/extendscript/script-compiler';
import { AutomationClient } from '@rasm/macos-automation/client';
import { ObjectModelError } from '@rasm/object-model/errors';
import type { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Cache, Data, Duration, Effect, Equal, Exit, Function, Option, Record, Result, Schema, Struct } from 'effect';
import type { RpcGroup } from 'effect/rpc';
import { Declarations } from '#/declarations';
import type { makeLinkedPlugins } from '#/linked-plugins';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPTS = Record.filterMap(products, ({ script }: AdobeProduct) => Result.fromNullishOr(script, Function.constVoid));
const UXP = new ScriptCompiler({ targets: UxpManifest.engine, async: true });
const EXTENDSCRIPT = { compiler: new ExtendScript(), language: 'JSLg' };

// --- [TYPES] ---------------------------------------------------------------------------

type EvaluationPeer = Peer<RpcGroup.Rpcs<typeof UxpPeer.Evaluate>, UxpPeer>;
type Route = Data.TaggedEnum<{ Linked: { readonly peer: EvaluationPeer }; Unlinked: object; Script: { readonly compiler: ScriptCompiler; readonly languageArgument: Record.ReadonlyRecord<string, Schema.Json> } }>;

const Route = Data.taggedEnum<Route>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeScriptRunner = Effect.fnUntraced(function* (plugins: Pick<Effect.Success<ReturnType<typeof makeLinkedPlugins<EvaluationPeer>>>, 'find' | 'isInstalled' | 'awaitLinked'>) {
    const [server, declarations] = yield* Effect.all([AutomationClient, Declarations]);
    const dictionaries = yield* Cache.makeWith(({ href }: { readonly href: string; readonly version: Option.Option<string> }) => server.dictionary({ url: new URL(href) }), { capacity: 128, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
    return Effect.fnUntraced(function* ({ application, watched }: ApplicationInterface, code: string) {
        const route = yield* Option.match(yield* plugins.find(application, UxpPeer.Evaluate), {
            onNone: Effect.fnUntraced(function* () {
                const hasInstalledPlugin = yield* plugins.isInstalled(application);
                const dictionary = yield* Option.exists(Record.get(SCRIPTS, application.product), ({ language }) => language !== undefined) || !hasInstalledPlugin
                    ? dictionaries.pipe(Cache.get({ href: application.url.href, version: Option.firstSomeOf([application.build, application.version]) }), Effect.asSome)
                    : Effect.succeedNone;
                const command = Option.flatMap(dictionary, ({ script }) => script);
                const commands = Option.toArray(dictionary).flatMap(({ command: entries }) => entries.map(Struct.get('name')));
                const languages = Option.toArray(command).flatMap(({ parameters }) => parameters.flatMap(({ name, enumerators }) => enumerators.map((term) => [name, term.code] as const)));
                const languageRoute = Array.findFirst([...Record.values(SCRIPTS), EXTENDSCRIPT], ({ compiler, language }) =>
                    Option.map(
                        Array.findFirst(languages, ([, offered]) => offered === language),
                        ([name, offered]) => Route.Script({ compiler, languageArgument: { [name]: { _tag: 'enumerator', name: offered } } }),
                    ),
                );
                return yield* Effect.fromOption(
                    Option.firstSomeOf([
                        languageRoute,
                        hasInstalledPlugin ? Option.some(Route.Unlinked()) : Option.none(),
                        Option.zipWith(dictionary, command, ({ suite }) =>
                            Route.Script({
                                compiler: Array.findFirst(Record.values(SCRIPTS), (script) => suite.some(({ code: suiteCode }) => suiteCode === script.suite)).pipe(
                                    Option.orElse(() => Option.filter(Record.get(SCRIPTS, application.product), ({ language }) => language === undefined)),
                                    Option.getOrElse(() => EXTENDSCRIPT),
                                ).compiler,
                                languageArgument: {},
                            }),
                        ),
                    ]),
                    SearchError.from({ _tag: 'Missing' }, `linked plugin or script command in the dictionary of ${application.name}`, { candidates: commands }),
                );
            }),
            onSome: (peer) => Effect.succeed(Route.Linked({ peer })),
        });
        const compiler = route._tag === 'Script' ? route.compiler : UXP;
        const script = yield* compiler.compile(code);
        yield* Equal.equals(compiler.targets, UxpManifest.engine) ? declarations.check(application, script.program) : Effect.void;
        const evaluate = (peer: EvaluationPeer) => Effect.catchTag(peer.client.evaluate({ code: script.source.text, label: script.label }), 'ObjectModelError', (error) => script.locate(error));
        return yield* Route.$match(route, {
            Linked: ({ peer }) => evaluate(peer),
            Unlinked: () => Effect.flatMap(plugins.awaitLinked({ application, watched }, UxpPeer.Evaluate), evaluate),
            Script: Effect.fnUntraced(function* ({ languageArgument }) {
                const { reply, written, released } = yield* server.execute({ instance: watched.instance, arguments: { direct: script.source.text, ...languageArgument } });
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
