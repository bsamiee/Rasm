import { Effect, Schema, Struct } from 'effect';
import { AutomationError } from '#/errors';
import { omitDefault } from '#/omit-default';

// --- [TYPES] ---------------------------------------------------------------------------

const optional = <S extends Schema.Constraint>(schema: S) => Schema.OptionFromOptionalKey(schema).pipe(Schema.withConstructorDefault(Effect.succeedNone));
const namedCode = { name: Schema.String, code: Schema.String };
const Term = Schema.Struct({ ...namedCode, respondsTo: Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const typedValue = { types: Schema.Array(Schema.String), list: Schema.Boolean };
const Command = Schema.Struct({ ...namedCode, parameters: Schema.Array(Schema.Struct({ ...namedCode, ...typedValue, optional: Schema.optionalKey(Schema.Boolean), enumerators: Schema.Array(Term) })), result: Schema.optionalKey(Schema.Struct(typedValue)) });

class Installation extends Schema.Opaque<Installation>()(
    Schema.Struct({
        url: Schema.URL,
        executable: optional(Schema.URL),
        identifier: Schema.String,
        name: Schema.String,
        ...Struct.Record(['bundleName', 'version', 'build'], optional(Schema.String)),
        scriptable: optional(Schema.Boolean),
        activationPolicy: Schema.Union([Schema.Literals(['regular', 'accessory', 'prohibited']), Schema.TemplateLiteral([Schema.Int])]),
        documentTypes: Schema.Struct({ role: Schema.optionalKey(Schema.String), extensions: Schema.Array(Schema.String) }).pipe(Schema.Array, optional),
        urlSchemes: Schema.String.pipe(Schema.Array, optional),
        multipleInstancesProhibited: optional(Schema.Boolean),
        quarantine: optional(Schema.Struct({ ...Struct.Record(['type', 'agentName', 'agentBundleIdentifier'], Schema.optionalKey(Schema.String)), ...Struct.Record(['originURL', 'dataURL'], Schema.optionalKey(Schema.URL)), timeStamp: Schema.optionalKey(Schema.DateTimeUtcFromString) })),
        claim: optional(Schema.Struct({ prefixes: Schema.Array(Schema.String), server: Schema.String, scope: Schema.String })),
        appIntents: Schema.Struct({
            identifier: Schema.String,
            title: Schema.optionalKey(Schema.String),
            openAppWhenRun: Schema.optionalKey(Schema.Boolean),
            supportedModes: Schema.Literals(['background', 'immediate', 'deferred', 'dynamic']).pipe(Schema.Array, Schema.optionalKey),
            parameters: Schema.Array(Schema.Struct({ name: Schema.String, isOptional: Schema.Boolean })),
        }).pipe(Schema.Array, optional),
        unreadable: omitDefault(Schema.Array(AutomationError.Json), []),
    }),
) {
    static readonly ScriptingDictionary = Schema.Struct({ ...Struct.Record(['suite', 'class', 'record-type', 'value-type', 'enumeration'], Schema.Array(Term)), ...Struct.Record(['command', 'scriptCandidates'], Schema.Array(Command)), ...Struct.Record(['script', 'open'], optional(Command)) });
    static readonly Listing = Schema.Struct({ installations: Schema.Array(Installation), unreadable: Schema.Array(AutomationError.Json) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Installation };
