import { HostError } from '@rasm/object-model/host-error';
import { Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/unmatched';
import { Array, Cause, Option, Predicate, Schema, SchemaTransformation, String, Struct } from 'effect';
import { Rpc, RpcGroup, RpcMiddleware } from 'effect/rpc';

// --- [MODELS] --------------------------------------------------------------------------

const IllegalArgument = Schema.declare(Cause.isIllegalArgumentError, {
    toCodecJson: () => Schema.link<Cause.IllegalArgumentError>()(Schema.TaggedStruct('IllegalArgumentError', { message: Schema.String }), SchemaTransformation.transform({ decode: ({ message }) => new Cause.IllegalArgumentError(message), encode: ({ message }) => ({ _tag: 'IllegalArgumentError' as const, message }) })),
});
const RequestFailure = Schema.Union([Unmatched, HostError, IllegalArgument, Schema.ErrorInstance()]);
const request = <const Tag extends string, Payload extends Schema.Top & { readonly Result: Schema.Top }>(tag: Tag, payload: Payload) => Rpc.make<Tag, Payload, Payload['Result'], typeof RequestFailure>(tag, { payload, success: payload.Result, error: RequestFailure });
class Evaluation extends Schema.Class<Evaluation, { readonly brand: unique symbol }>('Evaluation')({ code: Schema.String, label: Schema.String }) {
    static readonly Result = Schema.Struct({ result: Schema.OptionFromOptionalKey(Schema.Json) });
    static readonly Rpcs = RpcGroup.make(request('evaluate', Evaluation));
    static readonly expression = (body: string, awaits: boolean) => `((alert, confirm, prompt) => ${awaits ? 'async ' : ''}function body() {\n${body}\n})((...message) => undefined, (...message) => false, (...message) => null)`;
    static readonly formatLabel = (body: string) => `Run ${Array.findFirst(body.split('\n'), (line) => Option.liftPredicate(line.trim(), String.isNonEmpty)).pipe(Option.getOrElse(() => 'script'))}`;
}
class Render extends Schema.Class<Render, { readonly brand: unique symbol }>('Render')({ target: Specifier.FromString }) {
    static readonly Result = Schema.Struct({ image: Schema.Uint8Array, width: Schema.Int, height: Schema.Int });
    static readonly Rpcs = RpcGroup.make(request('render', Render));

    get label(): string {
        return `Render ${this.target.leaf}`;
    }
}
const Written = Specifier.Reference.mapFields(Struct.assign({ written: Schema.Array(Schema.String) }));
class UxpPeer extends Schema.Class<UxpPeer, { readonly brand: unique symbol }>('UxpPeer')({
    application: Schema.Union([Schema.URLFromString.check(Schema.makeFilter(({ protocol }) => protocol === 'file:')), Schema.String]),
    plugin: Schema.String,
}) {
    static readonly path = '/link' as const;
    static readonly Event = Schema.Struct({
        name: Schema.String,
        target: Schema.OptionFromOptionalKey(Schema.String),
        detail: Schema.OptionFromOptionalKey(Schema.Json),
    });
    static readonly Rpcs = RpcGroup.make(Rpc.make('events', { success: UxpPeer.Event, error: Schema.ErrorInstance(), stream: true }));
    static readonly key = ({ application, plugin }: UxpPeer) => `${plugin} in ${Predicate.isString(application) ? application : application.href}`;
    static readonly runsIn =
        ({ url, name }: { readonly url: { readonly href: string }; readonly name: string }) =>
        ({ application }: { readonly application: { readonly href: string } | string }) =>
            Predicate.isString(application) ? application === name : application.href === url.href;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Dialogs extends RpcMiddleware.Service<Dialogs>()('@rasm/uxp/requests.shared/Dialogs', { error: HostError }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialogs, Evaluation, Render, RequestFailure, request, UxpPeer, Written };
