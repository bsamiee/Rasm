import { Array, Effect, Record, Schema, Struct } from 'effect';
import type { PackageJsonDependencySection } from 'nx/src/utils/package-json';

// --- [MODELS] --------------------------------------------------------------------------

class Dependencies extends Schema.Opaque<Dependencies>()(
    Schema.Struct(Struct.Record(['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] as const satisfies readonly PackageJsonDependencySection[], Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))))),
) {
    static readonly names = (held: Dependencies, collections: readonly PackageJsonDependencySection[] = Struct.keys(Dependencies.fields)): readonly string[] => Array.dedupe(collections.flatMap((collection) => Record.keys(held[collection])));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Dependencies };
