import { win32 } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const PackageDirectory = Schema.NonEmptyString.check(
    Schema.makeFilter(
        (name) => {
            const directory = NxWorkspace.normalizeRoot(name);
            return directory !== '.' && win32.parse(name).root === '' && !name.includes('\\') && !name.includes('\0') && NxWorkspace.isContained(directory);
        },
        { description: 'A relative directory under the SDK output directory' },
    ),
);

const Packages = Schema.Record(PackageDirectory, Schema.Struct({ source: Schema.NonEmptyString, version: Schema.NonEmptyString, parameters: Schema.String.pipe(Schema.Array, Schema.optionalKey) }));

const ReleaseAsset = Schema.Struct({ url: Schema.TemplateLiteralParser(['https://github.com/', Schema.String, Schema.Literals(['/releases/download/v', '/releases/download/']), Schema.String, '/', Schema.String]) });

const PulumiProject = {
    file: 'Pulumi.json',
    sdks: 'sdks',
    language: 'nodejs',
    Packages,
    Document: Schema.fromJsonString(Schema.Struct({ packages: Packages.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) })),
    Package: Schema.Struct({
        nx: Schema.Struct({
            metadata: Schema.Struct({
                pulumi: Schema.Struct({
                    appConfig: Schema.optionalKey(Schema.NonEmptyString),
                    builds: Schema.Record(Schema.String, Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
                    assets: Schema.Record(Schema.String, ReleaseAsset).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
                }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
            }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PulumiProject };
