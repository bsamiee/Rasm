import { existsSync, readdirSync, realpathSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Predicate, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Tool = { readonly name?: string; readonly version?: string; readonly types?: string; readonly optionalDependencies?: Record.ReadonlyRecord<string, string> };

const Source = Schema.Struct({ package: Schema.NonEmptyString, file: Schema.NonEmptyString, path: Schema.Array(Schema.String) });
const decodeComponents = Schema.decodeUnknownEffect(Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Unknown)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifestsOf = (name: string, base: string): readonly string[] =>
    Array.fromNullishOr(NxWorkspace.findManifest(name, base)).flatMap((found) => {
        const manifest = realpathSync(found);
        const { optionalDependencies = {} } = readJsonFile<Tool>(manifest);
        return [manifest, ...Record.keys(optionalDependencies).flatMap((dependency) => Array.fromNullishOr(NxWorkspace.findManifest(dependency, manifest)))];
    });
const filesBeside = (manifest: string): readonly string[] => readdirSync(dirname(manifest), { recursive: true, withFileTypes: true }).flatMap((entry) => (entry.isFile() ? [join(entry.parentPath, entry.name)] : []));

const read = ({ package: name, file, path }: typeof Source.Type, base: string) =>
    Effect.try({
        try: () => {
            const held = manifestsOf(name, base).filter((manifest) => existsSync(join(dirname(manifest), file)));
            const holder = Array.getUnsafe(held, 0);
            return { holder, components: path.reduce<unknown>((node, key) => (Predicate.hasProperty(node, key) ? node[key] : undefined), readJsonFile<object>(join(dirname(holder), file))) };
        },
        catch: (cause) => new Cause.UnknownError(cause, `${name} and its installed optional dependencies hold no ${file}`),
    }).pipe(
        Effect.flatMap(({ holder, components }) => decodeComponents(components).pipe(Effect.mapBoth({ onFailure: (cause) => new Cause.UnknownError(cause, `${file} of ${name} keys no versions by registry name at ${path.join('.')}`), onSuccess: (versions) => ({ holder, versions: Record.map(versions, Record.keys) }) }))),
    );

const Supported = {
    Source,
    read,
    replaced: (source: typeof Source.Type, dependencies: readonly string[], base: string) =>
        Effect.map(read(source, base), ({ holder, versions }) => {
            const provided = new Set(filesBeside(holder).map((at) => basename(at)));
            const files = dependencies.flatMap((dependency) =>
                Array.match(manifestsOf(dependency, base), {
                    onEmpty: Array.empty<{ readonly dependency: string; readonly file: string }>,
                    onNonEmpty: ([own, ...platforms]) => {
                        const { name = '', version = '', types } = readJsonFile<Tool>(own);
                        const native = platforms.flatMap(filesBeside).filter((at) => provided.has(basename(at)));
                        return (versions[name]?.includes(version) === true ? [...Array.fromNullishOr(types).map((at) => join(dirname(own), at)), ...native] : []).map((file) => ({ dependency, file }));
                    },
                }),
            );
            return { version: readJsonFile<Tool>(holder).version ?? '', files };
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Supported };
