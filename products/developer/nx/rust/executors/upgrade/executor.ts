import { join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { newest } from '@rasm/nx/newest';
import { run } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Option, Predicate, Record, Schema, SemVer, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { FetchHttpClient } from 'effect/http';
import { readReleases } from '#/registry';

// --- [MODELS] --------------------------------------------------------------------------

const Metadata = Schema.fromJsonString(
    Schema.Struct({
        workspace_root: Schema.String,
        packages: Schema.Array(
            Schema.Struct({
                manifest_path: Schema.String,
                dependencies: Schema.Array(Schema.Struct({ name: Schema.String, req: Schema.String, source: Schema.NullOr(Schema.String) })),
            }),
        ),
    }),
);

const Catalog = Schema.Struct({
    workspace: Schema.optionalKey(Schema.Struct({ dependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) })),
});

const CatalogEntry = Schema.Union([
    Schema.String,
    Schema.Struct({
        version: Schema.String,
        package: Schema.optionalKey(Schema.String),
        path: Schema.optionalKey(Schema.Never),
        git: Schema.optionalKey(Schema.Never),
        registry: Schema.optionalKey(Schema.Never),
    }),
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgradeRust = executor(
    Schema.Struct({
        cwd: Schema.String.annotate({ description: 'Cargo workspace root, relative to the Nx workspace root', default: '.' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('.'))),
        dylint: Schema.Boolean.annotate({ description: 'Runs cargo dylint upgrade --quiet before upgrading Cargo requirements when true', default: false }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Upgrades Dylint libraries when present, moves unpinned Cargo requirements to their newest releases including qualifying prereleases, formats manifests with Tombi when installed, and updates Cargo.lock',
    }),
    function* ({ cwd: at, dylint, dryRun }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const cwd = resolve(root, at);
        const words = dryRun ? ['--dry-run'] : [];
        const shell = { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' } as const;
        const dylintUpgrade = dryRun ? Console.log('would run: cargo dylint upgrade --quiet') : Effect.asVoid(run(['cargo', 'dylint', 'upgrade', '--quiet'], shell));
        yield* dylint ? dylintUpgrade : Effect.void;
        yield* run(['cargo', 'upgrade', '--incompatible', 'allow', ...words], shell);
        const { workspace_root: workspaceRoot, packages } = yield* run(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd }).pipe(Effect.map(Struct.get('stdout')), Effect.flatMap(Schema.decodeEffect(Metadata)));
        const { workspace } = yield* Toml.parse(yield* fs.readFileString(join(cwd, 'Cargo.toml'))).pipe(Effect.fromResult, Effect.flatMap(Schema.decodeUnknownEffect(Catalog)));
        const shared = Record.collect(Record.filter(workspace?.dependencies ?? {}, Schema.is(CatalogEntry)), (name, row) => (Predicate.isString(row) ? { name, req: row } : { name: row.package ?? name, req: row.version }));
        const required = Array.groupBy([...packages.flatMap(({ dependencies }) => dependencies.filter(({ source }) => source === 'registry+https://github.com/rust-lang/crates.io-index')), ...shared], Struct.get('name'));
        const names = Record.keys(Record.filter(required, (rows) => rows.every(({ req }) => !req.includes('-') && !req.startsWith('='))));
        const releases = yield* Effect.forEach(names, (name) => readReleases(name, { cwd }), { concurrency: 16 }).pipe(Effect.provide(FetchHttpClient.layer));
        const selected = Array.zip(names, releases).flatMap(([name, held]) => {
            const offered = held.filter(({ yanked }) => !yanked);
            const stable = Array.findFirst(offered, ({ version }) => !SemVer.isPrerelease(version));
            const above = Option.flatMap(stable, ({ version }) => newest(version, offered));
            return Option.toArray(above).flatMap(({ version }) => ['--package', `${name}@${SemVer.format(version)}`]);
        });
        yield* selected.length === 0 ? Effect.void : run(['cargo', 'upgrade', '--incompatible', 'allow', ...selected, ...words], shell);
        const manifests = Array.dedupe([join(workspaceRoot, 'Cargo.toml'), ...packages.map(Struct.get('manifest_path'))]);
        yield* dryRun ? Effect.void : run(['tombi', 'format', '--quiet', ...manifests], shell).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void));
        yield* run(['cargo', 'update', ...words], shell);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeRust };
