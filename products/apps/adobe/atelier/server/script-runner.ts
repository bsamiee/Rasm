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
import { Array, Data, Effect, Equal, Function, Option, Record, Result, Schema, Struct } from 'effect';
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
type Route = Data.TaggedEnum<{
    Linked: { readonly peer: EvaluationPeer };
    Unlinked: object;
    Script: { readonly compiler: ScriptCompiler; readonly command: string; readonly languageArgument: Record.ReadonlyRecord<string, Schema.Json> };
}>;

const Route = Data.taggedEnum<Route>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeScriptRunner = Effect.fnUntraced(function* (plugins: Pick<Effect.Success<ReturnType<typeof makeLinkedPlugins<EvaluationPeer>>>, 'lookup' | 'awaitLinked'>) {
    const [server, declarations] = yield* Effect.all([AutomationClient, Declarations]);
    return Effect.fn('execute Adobe script')(function* ({ application, watched }: ApplicationInterface, code: string) {
        const target = { application, watched };
        const { peer, canAwait } = yield* plugins.lookup(target, UxpPeer.Evaluate);
        const route = yield* Option.match(peer, {
            onNone: Effect.fnUntraced(function* () {
                const native = SCRIPTS[application.product];
                const linked = yield* canAwait;
                const dictionary =
                    native?.language !== undefined || !linked ? yield* Effect.asSome(server.dictionary({ url: application.url, instance: watched.instance })) : Option.none();
                const commands = Option.match(dictionary, { onNone: Array.empty, onSome: ({ scriptCandidates }) => scriptCandidates });
                const languageRoute = Array.findFirst([...(native === undefined ? [] : [native]), EXTENDSCRIPT], ({ compiler, language }) =>
                    Array.findFirst(commands, ({ code: command, parameters }) =>
                        Option.map(
                            Array.findFirst(parameters, ({ name, enumerators }) =>
                                enumerators.some(({ code }) => code === language) && parameters.every((parameter) => parameter.optional || parameter.name === 'direct' || parameter.name === name),
                            ),
                            ({ name }) => Route.Script({ command, compiler, languageArgument: { [name]: { _tag: 'enumerator', name: language ?? '' } } }),
                        ),
                    ),
                );
                return yield* Effect.fromOption(
                    Option.firstSomeOf([
                        languageRoute,
                        linked ? Option.some(Route.Unlinked()) : Option.none(),
                        Array.findFirst(commands, ({ code: command, parameters }) =>
                            parameters.every(({ optional, name }) => optional || name === 'direct')
                                ? Option.some(
                                      Route.Script({
                                          command,
                                          compiler: native?.language === undefined && (native?.suite === undefined || command.startsWith(native.suite)) ? native?.compiler ?? EXTENDSCRIPT.compiler : EXTENDSCRIPT.compiler,
                                          languageArgument: {},
                                      }),
                                  )
                                : Option.none(),
                        ),
                    ]),
                    SearchError.from({ _tag: 'Missing' }, `linked plugin or script command in the dictionary of ${application.name}`, { candidates: Option.toArray(dictionary).flatMap(({ command }) => command.map(Struct.get('name'))) }),
                );
            }),
            onSome: (peer) => Effect.succeed(Route.Linked({ peer })),
        });
        yield* Effect.annotateCurrentSpan({ application: application.identifier, instance: watched.instance, route: route._tag, ...(route._tag === 'Script' && { command: route.command }) });
        const compiler = route._tag === 'Script' ? route.compiler : UXP;
        const script = yield* compiler.compile(code);
        yield* Equal.equals(compiler.targets, UxpManifest.engine) ? declarations.check(application, script.program) : Effect.void;
        const evaluate = (peer: EvaluationPeer) => Effect.catchTag(peer.client.evaluate({ code: script.source.text, label: script.label }), 'ObjectModelError', (error) => script.locate(error));
        return yield* Route.$match(route, {
            Linked: ({ peer }) => evaluate(peer),
            Unlinked: () => Effect.flatMap(plugins.awaitLinked({ application, watched }, UxpPeer.Evaluate), evaluate),
            Script: Effect.fnUntraced(function* ({ command, languageArgument }) {
                const { reply, written, released } = yield* server.execute({ instance: watched.instance, command, arguments: { direct: script.source.text, ...languageArgument } });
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
