import type { AdobeProduct } from '@rasm/adobe-installation/product';
import type { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { ExtendScript } from '@rasm/extendscript/script';
import { ScriptCompiler } from '@rasm/extendscript/script-compiler';
import type { AppleEventValue } from '@rasm/macos-automation/application/apple-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { ObjectModelError } from '@rasm/object-model/errors';
import type { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Clock, Data, Duration, Effect, Equal, Function, Option, Record, Result, Schema, Struct } from 'effect';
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
    Script: { readonly compiler: ScriptCompiler; readonly command: string; readonly parameters: typeof AppleEventValue.Arguments.Type };
}>;

const Route = Data.taggedEnum<Route>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeScriptRunner = Effect.fnUntraced(function* (plugins: Pick<Effect.Success<ReturnType<typeof makeLinkedPlugins<EvaluationPeer>>>, 'lookup' | 'awaitLinked'>) {
    const [server, declarations] = yield* Effect.all([AutomationClient, Declarations]);
    return Effect.fn('execute Adobe script')(function* ({ application, watched }: ApplicationInterface, code: string, within?: Duration.Duration) {
        const target = { application, watched };
        const { instance } = watched;
        const deadline = within === undefined ? undefined : (yield* Clock.monotonicTimeNanos) + Duration.toNanosUnsafe(within);
        const expired = () => Effect.fail(AutomationError.of({ _tag: 'undelivered' }, `${application.name} script deadline`));
        const remaining: Effect.Effect<Duration.Duration | undefined, AutomationError> =
            deadline === undefined
                ? Effect.succeed(undefined)
                : Effect.flatMap(Clock.monotonicTimeNanos, (now) => now < deadline ? Effect.succeed(Duration.nanos(deadline - now)) : expired());
        const timed = <A, E, R>(operation: Effect.Effect<A, E, R>, orElse: () => Effect.Effect<never, AutomationError>) =>
            Effect.flatMap(remaining, (duration) => duration === undefined ? operation : Effect.timeoutOrElse(operation, { duration, orElse }));
        yield* Effect.annotateCurrentSpan({ application: application.identifier, instance });
        const { peer, canAwait } = yield* plugins.lookup(target, UxpPeer.Evaluate);
        const route = yield* Option.match(peer, {
            onNone: Effect.fnUntraced(function* () {
                const native = SCRIPTS[application.product];
                const linked = yield* canAwait;
                const read = Effect.flatMap(remaining, (within) => Effect.asSome(server.dictionary({ url: application.url, instance, prompting: !linked, ...(within !== undefined && { within }) })));
                const dictionary = yield* native?.language === undefined && linked
                    ? Effect.succeedNone
                    : Effect.catchIf(read, (error) => linked && !AutomationError.hasReason('cancelled', 'ended')(error), (error) => Effect.as(Effect.annotateCurrentSpan({ discovery: error.message }), Option.none()));
                const commands = Option.match(dictionary, { onNone: Array.empty, onSome: Struct.get('scriptCandidates') });
                const languageRoute = Array.findFirst([...Array.fromNullishOr(native), EXTENDSCRIPT], ({ compiler, language }) =>
                    language === undefined
                        ? Option.none()
                        : Array.findFirst(commands, ({ code: command, parameters }) =>
                              Option.map(
                                  Array.findFirst(parameters, (term) =>
                                      term.enumerators.some(({ code }) => code === language) && parameters.every((parameter) => parameter.optional || parameter.name === 'direct' || parameter === term),
                                  ),
                                  ({ code }) => Route.Script({ command, compiler, parameters: { [code]: { _tag: 'enumerator', name: language } } }),
                              ),
                          ),
                );
                const route = languageRoute.pipe(
                    Option.orElse(() => linked ? Option.some(Route.Unlinked()) : Array.findFirst(commands, ({ parameters }) => parameters.every(({ optional, name }) => optional || name === 'direct')).pipe(
                        Option.map(({ code: command }) => Route.Script({
                            command,
                            compiler: native?.language === undefined && (native?.suite === undefined || command.startsWith(native.suite)) ? native?.compiler ?? EXTENDSCRIPT.compiler : EXTENDSCRIPT.compiler,
                            parameters: {},
                        })),
                    )),
                );
                return yield* Effect.fromOption(
                    route,
                    SearchError.from({ _tag: 'Missing' }, `linked plugin or script command in the dictionary of ${application.name}`, { candidates: Option.toArray(dictionary).flatMap(({ command }) => command.map(Struct.get('name'))) }),
                );
            }),
            onSome: (peer) => Effect.succeed(Route.Linked({ peer })),
        });
        yield* Effect.annotateCurrentSpan({ route: route._tag, ...(route._tag === 'Script' && { command: route.command }) });
        yield* remaining;
        const compiler = route._tag === 'Script' ? route.compiler : UXP;
        const script = yield* compiler.compile(code);
        yield* Equal.equals(compiler.targets, UxpManifest.engine) ? declarations.check(application, script.program) : Effect.void;
        const evaluate = ({ client, identity }: EvaluationPeer) => Effect.andThen(
            Effect.annotateCurrentSpan({ plugin: identity.plugin }),
            timed(
                Effect.catchTag(client.evaluate({ code: script.source.text, label: script.label }), 'ObjectModelError', (error) => script.locate(error)),
                () => Effect.fail(AutomationError.of({ _tag: 'unansweredMayHaveRun' }, `${application.name} linked script`)),
            ),
        );
        return yield* Route.$match(route, {
            Linked: ({ peer }) => evaluate(peer),
            Unlinked: () => Effect.flatMap(timed(plugins.awaitLinked(target, UxpPeer.Evaluate), expired), evaluate),
            Script: Effect.fnUntraced(function* ({ command, parameters }) {
                const within = yield* remaining;
                const { reply, written, released } = yield* server.execute({ instance, command, ...(within !== undefined && { within }), arguments: { direct: script.source.text, ...parameters } });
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
