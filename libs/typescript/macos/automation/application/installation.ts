import { Effect, Schema, Struct } from 'effect';
import { ApplicationFailure } from '#/failure';

// --- [MODELS] --------------------------------------------------------------------------

const optional = <S extends Schema.Constraint>(schema: S) => Schema.OptionFromOptionalKey(schema).pipe(Schema.withConstructorDefault(Effect.succeedNone));
const Term = Schema.Struct({ name: Schema.String, code: Schema.String });
const Command = Term.mapFields(Struct.assign({ parameters: Schema.Array(Term.mapFields(Struct.assign({ types: Schema.Array(Schema.String), list: Schema.Boolean, enumerators: Schema.Array(Term) }))) }));
const Kind = Schema.Literals(['suite', 'command', 'class', 'record-type', 'value-type', 'enumeration']);
const Dictionary = Object.assign(Schema.Struct({ ...Struct.Record(Kind.literals, Schema.Array(Term)), command: Schema.Array(Command), script: optional(Command), open: optional(Command) }), { Kind });
class Installation extends Schema.Opaque<Installation, { readonly brand: unique symbol }>()(
    Schema.Struct({
        url: Schema.URL,
        executable: optional(Schema.URL),
        identifier: Schema.String,
        name: Schema.String,
        bundleName: optional(Schema.String),
        version: optional(Schema.String),
        build: optional(Schema.String),
        scriptable: optional(Schema.Boolean),
        activationPolicy: Schema.Union([Schema.Literals(['regular', 'accessory', 'prohibited']), Schema.TemplateLiteral([Schema.Int])]),
        documentTypes: Schema.Struct({ role: Schema.optionalKey(Schema.String), extensions: Schema.Array(Schema.String) }).pipe(Schema.Array, optional),
        urlSchemes: Schema.String.pipe(Schema.Array, optional),
        multipleInstancesProhibited: optional(Schema.Boolean),
        quarantine: optional(
            Schema.Struct({
                type: Schema.optionalKey(Schema.String),
                agentName: Schema.optionalKey(Schema.String),
                timeStamp: Schema.optionalKey(Schema.DateTimeUtcFromString),
            }),
        ),
        claim: optional(Schema.Struct({ prefixes: Schema.Array(Schema.String), server: Schema.String, scope: Schema.String })),
        appIntents: Schema.Struct({
            identifier: Schema.String,
            title: Schema.optionalKey(Schema.String),
            openAppWhenRun: Schema.Boolean,
            parameters: Schema.Array(Schema.Struct({ name: Schema.String, isOptional: Schema.Boolean })),
        }).pipe(Schema.Array, optional),
        unread: ApplicationFailure.Stated.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([])), Schema.withConstructorDefault(Effect.succeed([]))),
    }),
) {
    static readonly Dictionary = Dictionary;
    static readonly Listing = Schema.Struct({ installations: Schema.Array(Installation), unreadable: Schema.Array(ApplicationFailure.Stated) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Installation };
