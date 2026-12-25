import { Array, Effect, Function, Schema, SchemaTransformation, String } from 'effect';
import { HttpMethod } from 'effect/http';
import { Host } from 'effect/net';

// --- [TYPES] ---------------------------------------------------------------------------

const RequestRate = Schema.String.check(Schema.isPattern(/^[1-9]\d*$/v)).pipe(Schema.decodeTo(Schema.Int.check(Schema.isGreaterThan(0)), SchemaTransformation.numberFromString));
const AllowedRate = Schema.Union([Schema.Literal('*'), RequestRate]);
const Allow = Schema.String.pipe(Schema.decodeTo(Schema.Array(Schema.Literals([...HttpMethod.all])), SchemaTransformation.transform({ decode: (text): readonly HttpMethod.HttpMethod[] => text.split(',').map(String.trim).filter(HttpMethod.isHttpMethod), encode: Array.join(', ') })));

class Validation extends Schema.Opaque<Validation>()(Schema.Struct({ 'webhook-allowed-origin': Schema.optional(Schema.String), 'webhook-allowed-rate': Schema.optional(AllowedRate), allow: Schema.optional(Allow) })) {
    static readonly RequestRate = Schema.toType(RequestRate);
    static readonly AllowedRate = Schema.toType(AllowedRate);
    static readonly Origin = Schema.Trim.pipe(
        Schema.decodeTo(Schema.DomainNameFromString),
        Schema.check(Schema.makeFilter((name) => name !== '.', { expected: 'domain name below the root' })),
        Schema.decodeTo(Schema.toType(Schema.DomainName), SchemaTransformation.transform({ decode: Host.toRelative, encode: Function.identity })),
    );
    static readonly Request = Schema.Struct({ 'webhook-request-origin': Schema.optional(Schema.String), 'webhook-request-rate': Schema.optional(RequestRate.pipe(Schema.catchDecoding(() => Effect.succeedNone))), 'webhook-request-callback': Schema.optional(Schema.String) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Validation };
