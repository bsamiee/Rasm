import { join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Release } from '@rasm/nx/release';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, Option, Predicate, Record, Schema, SemVer, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { readReleases } from '#/read-releases';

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

const isCatalogEntry = Schema.is(Schema.Union([Schema.String, Schema.Struct({ version: Schema.String, package: Schema.optionalKey(Schema.String), ...Struct.Record(['path', 'git', 'registry'], Schema.optionalKey(Schema.Never)) })]));

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        cwd: executor.defaulted(Schema.String, '.', 'Cargo workspace root, relative to the Nx workspace root'),
        dylint: executor.defaulted(Schema.Boolean, false, 'Runs cargo dylint upgrade --quiet before upgrading Cargo requirements when true'),
        dryRun: executor.dryRun,
    }).annotate({
        description: 'Upgrades Dylint libraries when present, moves unpinned Cargo requirements to their newest releases including qualifying prereleases, formats manifests with Tombi when installed, and updates Cargo.lock',
    }),
    function* (options, { root }) {
        const shell = { cwd: resolve(root, options.cwd), stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' } as const;
        const words = options.dryRun ? ['--dry-run'] : [];
        const mutate = (argv: readonly [string, ...string[]]) => (options.dryRun ? Console.log(`would run: ${argv.join(' ')}`) : run(argv, shell));
        yield* options.dylint ? mutate(['cargo', 'dylint', 'upgrade', '--quiet']) : Effect.void;
        yield* run(['cargo', 'upgrade', '--incompatible', 'allow', ...words], shell);
        const metadata = yield* run(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd: shell.cwd }).pipe(Effect.map(Struct.get('stdout')), Effect.flatMap(NxWorkspace.decode(Metadata, 'cargo metadata')));
        const manifest = join(metadata.workspace_root, 'Cargo.toml');
        const { workspace } = yield* NxWorkspace.decodeFile(Catalog, manifest, { parse: Toml.parse });
        const shared = Record.collect(Record.filter(workspace?.dependencies ?? {}, isCatalogEntry), (name, row) => (Predicate.isString(row) ? { name, req: row } : { name: row.package ?? name, req: row.version }));
        const required = Array.groupBy([...metadata.packages.flatMap(({ dependencies }) => dependencies.filter(({ source }) => source === 'registry+https://github.com/rust-lang/crates.io-index')), ...shared], Struct.get('name'));
        const releases = yield* Effect.forEach(Record.keys(Record.filter(required, (rows) => rows.every(({ req }) => !req.includes('-') && !req.startsWith('=')))), (name) => readReleases(name, { cwd: shell.cwd }).pipe(Effect.map((held) => [name, held.filter(({ yanked }) => !yanked)] as const)), { concurrency: 16 });
        const selected = releases.flatMap(([name, offered]) =>
            Array.findFirst(offered, ({ version }) => !SemVer.isPrerelease(version)).pipe(
                Option.flatMap(({ version }) => Release.selectNewest(version, offered)),
                Option.match({ onNone: Array.empty<string>, onSome: ({ version }) => ['--package', `${name}@${SemVer.format(version)}`] }),
            ),
        );
        yield* Array.match(selected, { onEmpty: () => Effect.void, onNonEmpty: (packages) => run(['cargo', 'upgrade', '--incompatible', 'allow', ...packages, ...words], shell) });
        yield* Effect.catchReason(mutate(['tombi', 'format', '--quiet', ...Array.dedupe([manifest, ...metadata.packages.map(Struct.get('manifest_path'))])]), 'PlatformError', 'NotFound', () => Effect.void);
        yield* run(['cargo', 'update', ...words], shell);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
