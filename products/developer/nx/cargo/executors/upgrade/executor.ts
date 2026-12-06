import { join } from 'node:path';
import { executor, spawn } from '@rasm/nx/runtime';
import { newest } from '@rasm/nx/versioning';
import { Array, Effect, FileSystem, Option, Predicate, Record, Schema, SemVer, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { readReleases } from '#/registry';

// --- [MODELS] --------------------------------------------------------------------------

const Metadata = Schema.fromJsonString(Schema.Struct({ workspace_root: Schema.String, packages: Schema.Array(Schema.Struct({ manifest_path: Schema.String, dependencies: Schema.Array(Schema.Struct({ name: Schema.String, req: Schema.String, source: Schema.NullOr(Schema.String) })) })) }));
const Catalog = Schema.Struct({ workspace: Schema.optionalKey(Schema.Struct({ dependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) })) });
const Row = Schema.Union([Schema.String, Schema.Struct({ version: Schema.String, package: Schema.optionalKey(Schema.String), path: Schema.optionalKey(Schema.Never), git: Schema.optionalKey(Schema.Never), registry: Schema.optionalKey(Schema.Never) })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({ dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey) }).annotate({
        description: 'Moves each unpinned requirement to its newest release with cargo upgrade, formats the manifests it edits with tombi, then moves the lock with cargo update; a crates.io prerelease counts above a stable requirement where it names no commit build and is no older than the newest stable release',
    }),
    function* ({ dryRun }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const cwd = join(root, project.data.root);
        const words = dryRun ? ['--dry-run'] : [];
        const shell = { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' } as const;
        yield* spawn(['cargo', 'upgrade', '--incompatible', 'allow', ...words], shell);
        const { workspace_root: workspaceRoot, packages } = yield* Effect.flatMap(spawn(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd }), Schema.decodeEffect(Metadata));
        const { workspace } = yield* Toml.parse(yield* fs.readFileString(join(cwd, 'Cargo.toml'))).pipe(Effect.fromResult, Effect.flatMap(Schema.decodeUnknownEffect(Catalog)));
        const shared = Record.collect(Record.filter(workspace?.dependencies ?? {}, Schema.is(Row)), (name, row) => (Predicate.isString(row) ? { name, req: row } : { name: row.package ?? name, req: row.version }));
        const required = Array.groupBy([...packages.flatMap(({ dependencies }) => dependencies.filter(({ source }) => source === 'registry+https://github.com/rust-lang/crates.io-index')), ...shared], Struct.get('name'));
        const names = Record.keys(Record.filter(required, (rows) => rows.every(({ req }) => !req.includes('-') && !req.startsWith('='))));
        const releases = yield* Effect.forEach(names, (name) => readReleases(name, { cwd }), { concurrency: 'unbounded' });
        const selected = Array.zip(names, releases).flatMap(([name, held]) => {
            const offered = held.filter(({ yanked }) => !yanked);
            const stable = Array.findFirst(offered, ({ version }) => !SemVer.isPrerelease(version));
            const above = Option.flatMap(stable, ({ version }) => newest(version, offered));
            return Option.toArray(above).flatMap(({ version }) => ['--package', `${name}@${SemVer.format(version)}`]);
        });
        yield* selected.length === 0 ? Effect.void : spawn(['cargo', 'upgrade', '--incompatible', 'allow', ...selected, ...words], shell);
        const manifests = Array.dedupe([join(workspaceRoot, 'Cargo.toml'), ...packages.map(Struct.get('manifest_path'))]);
        yield* dryRun ? Effect.void : spawn(['tombi', 'format', '--quiet', ...manifests], shell);
        yield* spawn(['cargo', 'update', ...words], shell);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
