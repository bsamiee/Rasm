import { join, posix, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { hashArray } from '@nx/devkit';
import { hashObject } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Record, Schema, Struct } from 'effect';
import { Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const PACKAGE_SPEC = /^#(?:(?<name>[^@]+)@)?(?<version>[^@]+)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const TargetKind = Schema.Literals(['bench', 'bin', 'example', 'lib', 'test']);
const Lock = Schema.Struct({ package: Schema.Array(Schema.Struct({ ...Struct.Record(['name', 'version'], Schema.String), ...Struct.Record(['source', 'checksum'], Schema.optionalKey(Schema.String)) })) });
const Manifest = Schema.Struct({ profile: Schema.optionalKey(Schema.Unknown), workspace: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });
const Unit = Schema.Struct({
    pkg_id: Schema.String,
    target: Schema.Struct({ kind: Schema.NonEmptyArray(Schema.String), crate_types: Schema.Array(Schema.String), name: Schema.String, edition: Schema.String }),
    platform: Schema.NullOr(Schema.String),
    mode: Schema.String,
    features: Schema.Array(Schema.String),
    dependencies: Schema.Array(Schema.Struct({ index: Schema.Int, extern_crate_name: Schema.String, public: Schema.optionalKey(Schema.Boolean) })),
});
const UnitGraph = Schema.fromJsonString(Schema.Struct({ roots: Schema.Array(Schema.Int), units: Schema.Array(Unit) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTargetKind = Schema.is(TargetKind);

const identify = (root: string, id: string) => {
    const url = new URL(id.replace(/^path\+/v, ''));
    const { name = posix.basename(url.pathname, '.git'), version = '' } = PACKAGE_SPEC.exec(url.hash)?.groups ?? {};
    return { source: url.protocol === 'file:' ? NxWorkspace.relativize(root, fileURLToPath(url)) : id, name, version };
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const resolveUnits = Object.assign(
    executor(
        Schema.Struct({
            cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
            manifest: Schema.NonEmptyString.annotate({ description: 'Workspace manifest relative to the Nx workspace root' }),
            lockfile: Schema.NonEmptyString.annotate({ description: 'Cargo lockfile relative to the Nx workspace root' }),
            features: Schema.Array(Schema.String).annotate({ description: 'Feature flags the Cargo commands of the workspace pass' }),
            packages: Schema.Record(Schema.String, Schema.Array(TargetKind)).annotate({ description: 'Target kinds of each workspace package by name' }),
            outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root holding one file per package and target kind' }),
        }).annotate({ description: 'Writes a digest per package and target kind of the packages, checksums, revisions, features, and platforms Cargo compiles into it' }),
        function* ({ cwd, manifest, lockfile, features, packages, outputDir }, { root }) {
            const fs = yield* FileSystem.FileSystem;
            const directory = resolve(root, cwd);
            const [{ roots, units }, lock, { profile, workspace }] = yield* Effect.all(
                [
                    run(['cargo', 'build', '--unit-graph', '-Zunstable-options', '--workspace', '--all-targets', ...features, '--locked'], { cwd: directory, stderr: 'inherit' }).pipe(Effect.flatMap(({ stdout }) => NxWorkspace.decode(UnitGraph, 'cargo build --unit-graph')(stdout))),
                    NxWorkspace.decodeFile(Lock, lockfile, { root, parse: Toml.parse }),
                    NxWorkspace.decodeFile(Manifest, manifest, { root, parse: Toml.parse }),
                ],
                { concurrency: 'unbounded' },
            );
            const locked = Array.groupBy(lock.package, ({ name, version }) => `${name}@${version}`);
            const shared = hashObject({ profile, workspace: Struct.omit(workspace, ['default-members', 'dependencies', 'exclude', 'members']) });
            const digests = new Map<number, string>();
            const digest = (index: number): string =>
                digests.getOrInsertComputed(index, () =>
                    hashObject(
                        Array.fromNullishOr(units[index]).map(({ pkg_id, dependencies, ...unit }) => {
                            const identity = identify(root, pkg_id);
                            return { ...unit, ...identity, locked: locked[`${identity.name}@${identity.version}`], dependencies: dependencies.map(({ index: at, ...edge }) => ({ ...edge, unit: digest(at) })) };
                        }),
                    ),
                );
            const compiled = Array.groupBy(
                roots.flatMap((index) =>
                    Array.fromNullishOr(units[index]).map(({ pkg_id, target, mode }) => {
                        const [declared] = target.kind;
                        const kind = isTargetKind(declared) ? declared : 'lib';
                        const tested = mode === 'test' && (kind === 'lib' || kind === 'bin');
                        return { file: join(identify(root, pkg_id).name, tested ? 'test' : kind), digest: digest(index) };
                    }),
                ),
                Struct.get('file'),
            );
            const folder = resolve(root, outputDir);
            yield* fs.remove(folder, { recursive: true, force: true });
            yield* Effect.forEach(
                Record.toEntries(packages),
                ([name, kinds]) =>
                    fs.makeDirectory(join(folder, name), { recursive: true }).pipe(
                        Effect.andThen(
                            Effect.forEach(kinds, (kind) => {
                                const file = join(name, kind);
                                return fs.writeFileString(join(folder, file), `${hashArray([shared, ...(compiled[file] ?? []).map(Struct.get('digest'))])}\n`);
                            }),
                        ),
                    ),
                { concurrency: 'unbounded', discard: true },
            );
        },
    ),
    { TargetKind },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolveUnits };
