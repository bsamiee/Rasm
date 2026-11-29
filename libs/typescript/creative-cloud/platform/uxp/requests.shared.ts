import { HostError } from '@rasm/object-model/host-object';
import { Reference, Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/unmatched';
import { Array, Cause, Option, Schema, SchemaTransformation, String, Struct } from 'effect';
import { Rpc, RpcGroup, RpcMiddleware } from 'effect/rpc';

// --- [MODELS] --------------------------------------------------------------------------

const IllegalArgument = Schema.declare(Cause.isIllegalArgumentError, {
    expected: 'IllegalArgumentError',
    toCodecJson: () => Schema.link<Cause.IllegalArgumentError>()(Schema.TaggedStruct('IllegalArgumentError', { message: Schema.String }), SchemaTransformation.transform({ decode: ({ message }) => new Cause.IllegalArgumentError(message), encode: ({ message }) => ({ _tag: 'IllegalArgumentError' as const, message }) })),
});
const RequestFailure = Schema.Union([Unmatched, HostError, IllegalArgument, Schema.ErrorInstance()]);
const request = <const Tag extends string, Payload extends Schema.Top & { readonly Result: Schema.Top }>(tag: Tag, payload: Payload) => Rpc.make<Tag, Payload, Payload['Result'], typeof RequestFailure>(tag, { payload, success: payload.Result, error: RequestFailure });
class Evaluation extends Schema.Class<Evaluation, { readonly brand: unique symbol }>('Evaluation')({
    code: Schema.String.annotate({ description: 'Function expression the host evaluates and calls, awaiting what it returns' }),
    label: Schema.String.annotate({ description: 'Name of the undo step the evaluation runs in' }),
}) {
    static readonly Result = Schema.Struct({ result: Schema.OptionFromOptionalKey(Schema.Json) });
    static readonly Rpcs = RpcGroup.make(request('evaluate', Evaluation));
    static readonly expression = (body: string, awaits: boolean) => `((alert, confirm, prompt) => ${awaits ? 'async ' : ''}function body() {\n${body}\n})((...message) => undefined, (...message) => false, (...message) => null)`;
    static readonly formatLabel = (body: string) => `Run ${Array.findFirst(body.split('\n'), (line) => Option.liftPredicate(line.trim(), String.isNonEmpty)).pipe(Option.getOrElse(() => 'script'))}`;
}
class Render extends Schema.Class<Render, { readonly brand: unique symbol }>('Render')({
    target: Specifier.FromString.annotate({ description: 'Document, page, spread, artboard, layer, composition, or sequence specifier' }),
}) {
    static readonly Result = Schema.Struct({ image: Schema.Uint8Array, width: Schema.Int, height: Schema.Int });
    static readonly Rpcs = RpcGroup.make(request('render', Render));

    get label(): string {
        return `Render ${this.target.leaf}`;
    }
}
const Written = Reference.mapFields(Struct.assign({ written: Schema.Array(Schema.String) }));

// --- [SERVICES] ------------------------------------------------------------------------

class Dialogs extends RpcMiddleware.Service<Dialogs>()('@rasm/uxp/requests.shared/Dialogs', { error: HostError }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dialogs, Evaluation, Render, RequestFailure, request, Written };
