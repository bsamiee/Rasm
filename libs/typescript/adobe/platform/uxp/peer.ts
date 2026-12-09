import { OriginPolicy } from '@rasm/http/policy/origin';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { Array, Context, Effect, Layer, Option, Predicate, Schema, type Scope, String } from 'effect';
import { Rpc, RpcGroup, RpcMiddleware } from 'effect/rpc';

// --- [MODELS] --------------------------------------------------------------------------

const Result = Schema.Struct({ result: Schema.OptionFromOptionalKey(Schema.Json) });
const Failure = Schema.Union([SearchError, ObjectModelError, Schema.ErrorInstance()]);
const EvaluateGroup = RpcGroup.make(Rpc.make('evaluate', { payload: Schema.Struct({ code: Schema.String, label: Schema.String }), success: Result, error: Failure }));
const RenderGroup = RpcGroup.make(
    Rpc.make('render', {
        payload: Schema.Struct({ target: Specifier.FromString }),
        success: Schema.Struct({ image: Schema.Uint8Array, width: Schema.Int, height: Schema.Int }),
        error: Failure,
    }),
);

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
    static readonly Failure = Failure;

    // --- [RPCS]

    static readonly Events = RpcGroup.make(Rpc.make('events', { success: UxpPeer.Event, error: Schema.ErrorInstance(), stream: true }));
    static readonly Evaluate = Object.assign(EvaluateGroup, {
        Result,
        layer: <E extends typeof Failure.Type, R = never>(evaluate: (code: string, label: string) => Effect.Effect<Option.Option<Schema.Json>, E, R>) => EvaluateGroup.toLayer({ evaluate: ({ code, label }) => Effect.map(evaluate(code, label), (result) => ({ result })) }),
        wrapBody: (body: string, awaits: boolean) => `((alert, confirm, prompt) => ${awaits ? 'async ' : ''}function body() {\n${body}\n})((...message) => undefined, (...message) => false, (...message) => null)`,
        formatLabel: (body: string) => `Run ${Array.findFirst(String.linesIterator(body), String.hasNonWhitespace).pipe(Option.match({ onNone: () => 'script', onSome: String.trim }))}`,
    });
    static readonly Render = Object.assign(RenderGroup, {
        layer: <E extends typeof Failure.Type, R = never>(render: (target: Specifier) => Effect.Effect<{ readonly image: Schema.Uint8Array['Type']; readonly width: number; readonly height: number }, E, R>) => RenderGroup.toLayer({ render: ({ target }) => render(target) }),
    });

    // --- [OPERATIONS]

    static readonly group = <R extends Rpc.Any>(rpcs: RpcGroup.RpcGroup<R>) => UxpPeer.Events.merge(rpcs.middleware(Dialogs));
    static readonly dialogs = <R>(effect: Effect.Effect<unknown, ObjectModelError, Scope.Scope | R>) =>
        Effect.context<R>().pipe(
            Effect.map((services) => Dialogs.of((request) => Effect.updateContext(effect, (scope: Context.Context<Scope.Scope>) => Context.merge(services, scope)).pipe(Effect.andThen(request), Effect.scoped))),
            Layer.effect(Dialogs),
        );
    static readonly listener = (origin: string = UxpPeer.origin) => ({
        path: UxpPeer.path,
        origin: OriginPolicy.make({ trustedOrigins: [origin] }),
        peer: UxpPeer,
        key: ({ application, plugin }: UxpPeer) => `${plugin} in ${Predicate.isString(application) ? application : application.href}`,
    });
    static readonly runsIn =
        ({ url, name }: { readonly url: { readonly href: string }; readonly name: string }) =>
        ({ application }: { readonly application: { readonly href: string } | string }) =>
            Predicate.isString(application) ? application === name : application.href === url.href;
}

// --- [SERVICES] ------------------------------------------------------------------------

const Dialogs = RpcMiddleware.Service<{ readonly _tag: '@rasm/uxp/peer/Dialogs' }>()('@rasm/uxp/peer/Dialogs', { error: ObjectModelError });

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpPeer };
