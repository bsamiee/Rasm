import { HostError } from '@rasm/object-model/host-error';
import { Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/unmatched';
import { Array, Cause, Context, Effect, Layer, Option, Predicate, Schema, SchemaTransformation, type Scope, String } from 'effect';
import { Rpc, RpcGroup, RpcMiddleware } from 'effect/rpc';

// --- [MODELS] --------------------------------------------------------------------------

const IllegalArgument = Schema.declare(Cause.isIllegalArgumentError, {
    toCodecJson: () => Schema.link<Cause.IllegalArgumentError>()(Schema.TaggedStruct('IllegalArgumentError', { message: Schema.String }), SchemaTransformation.transform({ decode: ({ message }) => new Cause.IllegalArgumentError(message), encode: ({ message }) => ({ _tag: 'IllegalArgumentError' as const, message }) })),
});
const EvaluateResult = Schema.Struct({ result: Schema.OptionFromOptionalKey(Schema.Json) });

class UxpPeer extends Schema.Class<UxpPeer, { readonly brand: unique symbol }>('UxpPeer')({
    application: Schema.Union([Schema.URLFromString.check(Schema.makeFilter(({ protocol }) => protocol === 'file:')), Schema.String]),
    plugin: Schema.String,
}) {
    // --- [CONSTANTS]

    static readonly path = '/link' as const;
    static readonly origin = 'file://' as const;

    // --- [SCHEMAS]

    static readonly Event = Schema.Struct({
        name: Schema.String,
        target: Schema.OptionFromOptionalKey(Schema.String),
        detail: Schema.OptionFromOptionalKey(Schema.Json),
    });
    static readonly Failure = Schema.Union([Unmatched, HostError, IllegalArgument, Schema.ErrorInstance()]);

    // --- [RPCS]

    static readonly rpc = <const Tag extends string, Payload extends Schema.Top & { readonly Result: Schema.Top }>(tag: Tag, payload: Payload) => Rpc.make<Tag, Payload, Payload['Result'], typeof UxpPeer.Failure>(tag, { payload, success: payload.Result, error: UxpPeer.Failure });
    static readonly Events = RpcGroup.make(Rpc.make('events', { success: UxpPeer.Event, error: Schema.ErrorInstance(), stream: true }));
    static readonly Evaluate = Object.assign(RpcGroup.make(Rpc.make('evaluate', { payload: Schema.Struct({ code: Schema.String, label: Schema.String }), success: EvaluateResult, error: UxpPeer.Failure })), {
        Result: EvaluateResult,
        wrapBody: (body: string, awaits: boolean) => `((alert, confirm, prompt) => ${awaits ? 'async ' : ''}function body() {\n${body}\n})((...message) => undefined, (...message) => false, (...message) => null)`,
        formatLabel: (body: string) => `Run ${Array.findFirst(String.linesIterator(body), String.hasNonWhitespace).pipe(Option.match({ onNone: () => 'script', onSome: String.trim }))}`,
    });
    static readonly Render = RpcGroup.make(
        Rpc.make('render', {
            payload: Schema.Struct({ target: Specifier.FromString }),
            success: Schema.Struct({ image: Schema.Uint8Array, width: Schema.Int, height: Schema.Int }),
            error: UxpPeer.Failure,
        }),
    );

    // --- [OPERATIONS]

    static readonly group = <R extends Rpc.Any>(rpcs: RpcGroup.RpcGroup<R>) => UxpPeer.Events.merge(rpcs.middleware(Dialogs));
    static readonly dialogs = <R>(effect: Effect.Effect<unknown, HostError, Scope.Scope | R>) =>
        Layer.effect(
            Dialogs,
            Effect.gen(function* () {
                const services = yield* Effect.context<R>();
                const suppress = Effect.updateContext(effect, (scope: Context.Context<Scope.Scope>) => Context.merge(services, scope));
                return (request) => Effect.scoped(Effect.andThen(suppress, request));
            }),
        );
    static readonly listener = (origin: string | Predicate.Predicate<Option.Option<string>> = UxpPeer.origin) => ({
        path: UxpPeer.path,
        origin,
        peer: UxpPeer,
        key: ({ application, plugin }: UxpPeer) => `${plugin} in ${Predicate.isString(application) ? application : application.href}`,
    });
    static readonly runsIn =
        ({ url, name }: { readonly url: { readonly href: string }; readonly name: string }) =>
        ({ application }: { readonly application: { readonly href: string } | string }) =>
            Predicate.isString(application) ? application === name : application.href === url.href;
}

// --- [SERVICES] ------------------------------------------------------------------------

const Dialogs = RpcMiddleware.Service<{ readonly _tag: '@rasm/uxp/peer.shared/Dialogs' }>()('@rasm/uxp/peer.shared/Dialogs', { error: HostError });

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPeer };
