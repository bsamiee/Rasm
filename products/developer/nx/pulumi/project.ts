import { win32 } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const PulumiProject = {
    file: 'Pulumi.json',
    sdks: 'sdks',
    language: 'nodejs',
    Packages,
    Document: Schema.fromJsonString(Schema.Struct({ packages: Packages.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PulumiProject };
