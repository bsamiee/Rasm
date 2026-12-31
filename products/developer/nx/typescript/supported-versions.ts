import { existsSync, globSync, realpathSync } from 'node:fs';
import { basename, dirname, join, posix } from 'node:path';
import { escapeGlob, readJsonFile } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Predicate, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Source = Schema.Struct({ package: Schema.NonEmptyString, file: Schema.NonEmptyString, path: Schema.Array(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeComponents = Schema.decodeUnknownEffect(Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Unknown)));

const installedManifests = (name: string, base: string): readonly string[] =>
    Array.fromNullishOr(NxWorkspace.findManifest(name, base))
        .map((manifestPath) => realpathSync(manifestPath))
        .flatMap((manifest) => [manifest, ...Record.keys(readJsonFile<PackageJson>(manifest).optionalDependencies ?? {}).flatMap((dependency) => Array.fromNullishOr(NxWorkspace.findManifest(dependency, manifest)))]);

const read = ({ package: name, file, path }: typeof Source.Type, base: string) =>
    Effect.try({
        try: () => {
            const holder = Array.getUnsafe(
                installedManifests(name, base).filter((manifest) => existsSync(join(dirname(manifest), file))),
                0,
            );

            return { version: readJsonFile<PackageJson>(holder).version, folder: dirname(holder), components: path.reduce<unknown>((node, key) => (Predicate.hasProperty(node, key) ? node[key] : undefined), readJsonFile<object>(join(dirname(holder), file))) };
        },
        catch: (cause) => new Cause.UnknownError(cause, `${name} and its installed optional dependencies hold no ${file}`),
    }).pipe(
        Effect.flatMap(({ components, ...holder }) =>
            decodeComponents(components).pipe(Effect.mapBoth({ onFailure: (cause) => new Cause.UnknownError(cause, `${file} of ${name} keys no versions by registry name at ${path.join('.')}`), onSuccess: (versions) => ({ ...holder, versions: Record.map(versions, Record.keys) }) })),
        ),
    );

const SupportedVersions = {
    Source,
    read,
    patched: (source: typeof Source.Type, dependencies: readonly string[], base: string) =>
        Effect.map(read(source, base), ({ version, folder, versions }) => ({
            version,
            files: dependencies.flatMap((dependency) =>
                Array.fromNullishOr(NxWorkspace.findManifest(dependency, base))
                    .map((own) => readJsonFile<PackageJson>(own))
                    .filter((own) => versions[own.name]?.includes(own.version) === true)
                    .flatMap((own) => installedManifests(dependency, base).map((manifest) => ({ home: dirname(manifest), release: [own.name, own.version] as const })))
                    .flatMap(({ home, release }) => globSync('**/*.original', { cwd: home, exclude: ['node_modules/**'] }).map((original) => ({ file: join(home, original.slice(0, -'.original'.length)), release })))
                    .map(({ file, release }) => ({ dependency, file, release, published: globSync(posix.join('**', ...[...release, basename(file)].map(escapeGlob)), { cwd: folder }).map((match) => join(folder, match)) })),
            ),
        })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SupportedVersions };
