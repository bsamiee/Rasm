import { existsSync, readdirSync, realpathSync } from 'node:fs';
import { basename, dirname, join, relative, sep } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Predicate, Record, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const BACKUP = '.original';
const METADATA = /^(?:package\.json|(?:licen[cs]e|notice|readme)(?:\.[^.]+)?)$/iv;
const STOCK_LIB = /^lib(?:\..+)?\.d\.ts$/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Tool = { readonly name?: string; readonly version?: string; readonly types?: string; readonly optionalDependencies?: Record.ReadonlyRecord<string, string> };

const Source = Schema.Struct({ package: Schema.NonEmptyString, file: Schema.NonEmptyString, path: Schema.Array(Schema.String) });
const decodeComponents = Schema.decodeUnknownEffect(Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Unknown)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const optionalsOf = (manifest: string, optionalDependencies: Record.ReadonlyRecord<string, string> = {}): readonly string[] => Record.keys(optionalDependencies).flatMap((dependency) => Array.fromNullishOr(NxWorkspace.findManifest(dependency, manifest)));
const filesBeside = (manifest: string): readonly string[] => {
    const dir = dirname(manifest);
    return readdirSync(dir, { recursive: true, withFileTypes: true }).flatMap((entry) => {
        const at = join(entry.parentPath, entry.name);
        return entry.isFile() && !relative(dir, at).split(sep).includes('node_modules') ? [at] : [];
    });
};

const read = ({ package: name, file, path }: typeof Source.Type, base: string) =>
    Effect.try({
        try: () => {
            const held = Array.fromNullishOr(NxWorkspace.findManifest(name, base))
                .flatMap((found) => {
                    const manifest = realpathSync(found);
                    return [manifest, ...optionalsOf(manifest, readJsonFile<Tool>(manifest).optionalDependencies)];
                })
                .filter((manifest) => existsSync(join(dirname(manifest), file)));
            const holder = Array.getUnsafe(held, 0);
            return { holder, version: readJsonFile<Tool>(holder).version ?? '', components: path.reduce<unknown>((node, key) => (Predicate.hasProperty(node, key) ? node[key] : undefined), readJsonFile<object>(join(dirname(holder), file))) };
        },
        catch: (cause) => new Cause.UnknownError(cause, `${name} and its installed optional dependencies hold no ${file}`),
    }).pipe(
        Effect.flatMap(({ holder, version, components }) =>
            decodeComponents(components).pipe(Effect.mapBoth({ onFailure: (cause) => new Cause.UnknownError(cause, `${file} of ${name} keys no versions by registry name at ${path.join('.')}`), onSuccess: (versions) => ({ holder, version, versions: Record.map(versions, Record.keys) }) })),
        ),
    );

const Supported = {
    Source,
    read,
    replaced: (source: typeof Source.Type, dependencies: readonly string[], base: string) =>
        Effect.map(read(source, base), ({ holder, version: holderVersion, versions }) => {
            const sourceFile = join(dirname(holder), source.file);
            const provided = new Set(
                filesBeside(holder)
                    .filter((at) => {
                        const file = basename(at);
                        return at !== sourceFile && !METADATA.test(file) && !STOCK_LIB.test(file) && !file.endsWith(BACKUP);
                    })
                    .map((at) => basename(at)),
            );
            const files = dependencies.flatMap((dependency) =>
                Array.fromNullishOr(NxWorkspace.findManifest(dependency, base)).flatMap((found) => {
                    const { name = '', version = '', types, optionalDependencies } = readJsonFile<Tool>(found);
                    return Array.fromNullishOr(versions[name]?.includes(version) === true ? realpathSync(found) : undefined).flatMap((own) => {
                        const optionals = optionalsOf(own, optionalDependencies);
                        const ownFiles = filesBeside(own);
                        const optionalFiles = optionals.flatMap(filesBeside);
                        const patched = [...ownFiles, ...optionalFiles].flatMap((at) => (at.endsWith(BACKUP) ? [at.slice(0, -BACKUP.length)] : [])).filter(existsSync);
                        const matched = (optionals.length > 0 ? optionalFiles : ownFiles).filter((at) => !at.endsWith(BACKUP) && provided.has(basename(at)));
                        const declared = Array.fromNullishOr(types)
                            .map((at) => join(dirname(own), at))
                            .filter(existsSync);
                        return Array.dedupe([...declared, ...matched, ...patched]).map((file) => ({ dependency, file }));
                    });
                }),
            );
            return { version: holderVersion, files };
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Supported };
