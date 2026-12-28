import type { AdobeProduct } from '@rasm/adobe-installation/product';
import type { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { AutomationTools } from '@rasm/automation-tools/tools';
import { ExtendScript } from '@rasm/extendscript/script';
import { ScriptCompiler } from '@rasm/extendscript/script-compiler';
import type { AppleEventValue } from '@rasm/macos-automation/application/apple-event';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { ToolCall } from '@rasm/mcp/tool-call';
import { ObjectModelError } from '@rasm/object-model/errors';
import type { Peer } from '@rasm/rpc/transport/peer';
import { SearchError } from '@rasm/search/errors';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Clock, Data, Duration, Effect, Equal, Formatter, Function, Match, Option, Record, Result, Schema, Struct } from 'effect';
import { McpSchema } from 'effect/ai';
import { RpcClientError, type RpcGroup } from 'effect/rpc';
import { Declarations } from '#/declarations';
import type { makeLinkedPlugins } from '#/linked-plugins';
import { products } from '#/products';

// --- [VALUES] --------------------------------------------------------------------------

const SCRIPTS = Record.filterMap(products, ({ script }: AdobeProduct) => Result.fromNullishOr(script, Function.constVoid));
const UXP = new ScriptCompiler({ targets: UxpManifest.engine, async: true });
const EXTENDSCRIPT = { compiler: new ExtendScript(), language: 'JSLg' };
const DIRECT = '----';

// --- [TYPES] ---------------------------------------------------------------------------

type EvaluationPeer = Peer<RpcGroup.Rpcs<typeof UxpPeer.Evaluate>, UxpPeer>;
type Route = Data.TaggedEnum<{ Linked: { readonly peer: EvaluationPeer }; Unlinked: object; Script: { readonly compiler: ScriptCompiler; readonly command: string; readonly parameters: typeof AppleEventValue.Arguments.Type } }>;

const Route = Data.taggedEnum<Route>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEvidence = Schema.encodeEffect(Schema.toCodecJson(AutomationTools.tools.execute_script.successSchema.mapFields(Struct.pick(['written', 'released']))));
const scriptOf = (native: AdobeProduct['script'], { scriptCandidates }: typeof Installation.ScriptingDictionary.Type) => {
    const suite = native?.suite;
    const candidates = suite === undefined ? scriptCandidates : scriptCandidates.filter(({ code }) => code.startsWith(suite));
    const compiler = native?.language === undefined ? (native?.compiler ?? EXTENDSCRIPT.compiler) : EXTENDSCRIPT.compiler;
    const inLanguage = (language: string, engine: ScriptCompiler) =>
        Array.findFirst(candidates, ({ code, parameters }) =>
            Array.findFirst(parameters, (term) => term.code !== DIRECT && !term.list && term.enumerators.some((enumerator) => enumerator.code === language) && parameters.every((parameter) => parameter.optional === true || parameter.code === DIRECT || parameter === term)).pipe(
                Option.map((term) => Route.Script({ command: code, compiler: engine, parameters: { [term.code]: { _tag: 'enumerator', name: language } } })),
            ),
        );
    const preferred = native?.language === undefined ? Option.none() : inLanguage(native.language, native.compiler);
    return preferred.pipe(
        Option.orElse(() => inLanguage(EXTENDSCRIPT.language, compiler)),
        Option.orElse(() => (native?.language === undefined ? Array.findFirst(candidates, ({ parameters }) => parameters.every(({ optional, code }) => optional === true || code === DIRECT)).pipe(Option.map(({ code }) => Route.Script({ command: code, compiler, parameters: {} }))) : Option.none())),
    );
};

const makeScriptRunner = Effect.fnUntraced(function* (plugins: Pick<Effect.Success<ReturnType<typeof makeLinkedPlugins<EvaluationPeer>>>, 'lookup' | 'awaitLinked' | 'owner'>) {
    const [server, declarations] = yield* Effect.all([AutomationClient, Declarations]);
    return Effect.fn('execute Adobe script')(function* (target: ApplicationInterface, code: string, within?: Duration.Duration) {
        const {
            application,
            watched: { instance },
        } = target;
        const deadline = within === undefined ? undefined : (yield* Clock.monotonicTimeNanos) + Duration.toNanosUnsafe(within);
        const expired = () => Effect.fail(AutomationError.of({ _tag: 'undelivered' }, `${application.name} script deadline`));
        const remaining: Effect.Effect<Duration.Duration | undefined, AutomationError> = deadline === undefined ? Effect.undefined : Effect.flatMap(Clock.monotonicTimeNanos, (now) => (now < deadline ? Effect.succeed(Duration.nanos(deadline - now)) : expired()));
        const unanswered = (cause?: unknown) => Effect.fail(AutomationError.of({ _tag: 'unansweredMayHaveRun' }, `${application.name} script`, { cause }));
        const timed = <A, E, R>(start: (budget: Duration.Duration | undefined) => Effect.Effect<A, E, R>, orElse: () => Effect.Effect<never, AutomationError>) => Effect.flatMap(remaining, (duration) => (duration === undefined ? start(duration) : Effect.timeoutOrElse(start(duration), { duration, orElse })));
        yield* Effect.annotateCurrentSpan({ application: application.identifier, instance, ...(within !== undefined && { within: Duration.toMillis(within) }) });
        const discover = Effect.fnUntraced(function* (canAwait: boolean) {
            const native = SCRIPTS[application.product] ?? SCRIPTS[application.identifier];
            const read = Effect.gen(function* () {
                const budget = yield* remaining;
                const dictionary = yield* server.dictionary({ url: application.url, instance, prompting: !canAwait, ...(budget !== undefined && { within: budget }) });
                const script = scriptOf(native, dictionary);
                return yield* canAwait ? Effect.succeed(Option.getOrElse(script, Route.Unlinked)) : Effect.fromOption(script, () => SearchError.from({ _tag: 'Missing' }, `linked plugin or script command in the dictionary of ${application.name}`, { candidates: dictionary.command.map(Struct.get('name')) })());
            });
            return yield* canAwait && native?.language === undefined
                ? Effect.succeed(Route.Unlinked())
                : Effect.catchIf(
                      read,
                      (error) => canAwait && AutomationError.hasReason('reported', 'unanswered', 'unresponsive', 'circuitOpen')(error),
                      (error) => Effect.as(Effect.annotateCurrentSpan({ discovery: error.reason._tag === 'reported' ? error.reason.code : error.reason._tag }), Route.Unlinked()),
                  );
        });
        const prepare = Effect.gen(function* () {
            const { peer, canAwait } = yield* plugins.lookup(target, UxpPeer.Evaluate);
            const route = Option.isSome(peer) ? Route.Linked({ peer: peer.value }) : yield* Effect.flatMap(canAwait, discover);
            yield* Effect.annotateCurrentSpan({ route: route._tag, ...(route._tag === 'Script' && { command: route.command }) });
            yield* remaining;
            const compiler = route._tag === 'Script' ? route.compiler : UXP;
            const script = yield* compiler.compile(code);
            yield* remaining;
            yield* Equal.equals(compiler.targets, UxpManifest.engine) ? declarations.check(application, script.program) : Effect.void;
            yield* route._tag === 'Linked' ? plugins.owner(route.peer.identity, instance) : Effect.void;
            const destination = route._tag === 'Unlinked' ? Route.Linked({ peer: yield* plugins.awaitLinked(target, UxpPeer.Evaluate) }) : route;
            return { destination, script };
        });
        const { destination, script } = yield* timed(() => prepare, expired).pipe(Effect.tapError(() => Effect.annotateCurrentSpan({ delivery: 'undelivered' })));
        return yield* Match.valueTags(destination, {
            Linked: Effect.fnUntraced(function* ({ peer: { client, identity } }) {
                yield* Effect.annotateCurrentSpan({ plugin: identity.plugin });
                return yield* timed(() => client.evaluate({ code: script.source.text, label: script.label }), unanswered).pipe(
                    Effect.tap(() => Effect.annotateCurrentSpan({ delivery: 'replied' })),
                    Effect.catchTag('ObjectModelError', (error) => script.locate(error)),
                    Effect.catchIf(Schema.is(RpcClientError.RpcClientError), unanswered),
                );
            }),
            Script: Effect.fnUntraced(function* ({ command, parameters }) {
                const { reply, ...execution } = yield* timed((budget) => server.execute({ instance, command, ...(budget !== undefined && { within: budget }), arguments: { [DIRECT]: script.source.text, ...parameters } }), unanswered).pipe(Effect.catchTag('RpcClientError', unanswered));
                yield* Effect.annotateCurrentSpan({ delivery: 'replied', writes: Result.isSuccess(execution.written) ? execution.written.success.length : 'unreadable', ...(execution.released !== undefined && { release: execution.released.reason._tag }) });
                const result = yield* script
                    .decode(Schema.Json)(reply)
                    .pipe(
                        Effect.catchTag('SchemaError', ObjectModelError.refused(`${application.name} script reply`)),
                        Effect.tapError(() =>
                            execution.released === undefined && Result.isSuccess(execution.written) && Array.isReadonlyArrayEmpty(execution.written.success)
                                ? Effect.void
                                : encodeEvidence(execution).pipe(
                                      Effect.flatMap((evidence) => ToolCall.use(({ addContent }) => addContent(McpSchema.TextContent.make({ text: Formatter.formatJson(evidence) })))),
                                      Effect.ignore({ log: 'Warn', message: 'script execution evidence could not be encoded' }),
                                  ),
                        ),
                    );
                return { result, ...execution };
            }),
        }).pipe(Effect.tapError((error) => (Schema.is(AutomationError)(error) ? Effect.annotateCurrentSpan({ delivery: error.reason._tag }) : Effect.void)));
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { makeScriptRunner };
