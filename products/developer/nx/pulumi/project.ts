import { Effect, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Packages = Schema.Record(Schema.String, Schema.Struct({ source: Schema.NonEmptyString, version: Schema.NonEmptyString, parameters: Schema.String.pipe(Schema.Array, Schema.optionalKey) }));

const ReleaseAsset = Schema.Struct({ url: Schema.TemplateLiteralParser(['https://github.com/', Schema.String, Schema.Literals(['/releases/download/v', '/releases/download/']), Schema.String, '/', Schema.String]) });

const PulumiProject = {
    file: 'Pulumi.json',
    sdks: 'sdks',
    language: 'nodejs',
    Packages,
    Document: Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, packages: Packages.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) })),
    Package: Schema.Struct({
        nx: Schema.Struct({
            metadata: Schema.Struct({ pulumi: Schema.Struct({ appConfig: Schema.optionalKey(Schema.NonEmptyString), assets: Schema.Record(Schema.String, ReleaseAsset).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }).pipe(
                Schema.withDecodingDefaultKey(Effect.succeed({})),
            ),
        }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PulumiProject };
