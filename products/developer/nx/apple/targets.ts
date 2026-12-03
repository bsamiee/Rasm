import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import type { ProjectConfiguration, TargetConfiguration } from '@nx/devkit';
import { executors, PLATFORM, type Verbs } from '@rasm/nx/inference';
import { type Array, Cause, Effect, FileSystem, Schema } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import collection from '#/executors.json' with { type: 'json' };
import type { Run } from '#/executors/run/executor';
import generated from '#/generators.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

interface Part {
    readonly root: string;
    readonly name: string;
    readonly file: string;
    readonly technologies: Array.NonEmptyReadonlyArray<string>;
    readonly tools: Verbs;
    readonly published?: TargetConfiguration;
    readonly release?: NonNullable<ProjectConfiguration['release']>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLUGIN = plugin.name;
const EXECUTORS = executors(PLUGIN, collection.executors);
const GENERATORS = executors(PLUGIN, generated.generators);
const CORE = `${PLUGIN}-${platform}-${arch}`;
const BUILDER = 'mise deps install nx-apple';
const NOTARY = { key: 'ASC_API_KEY_P8', keyId: 'ASC_API_KEY_ID', issuer: 'ASC_API_ISSUER_ID' } as const;
const SIGNED = { development: 'Apple Development', distribution: 'Developer ID Application' } as const;
const APPCAST = { key: 'SPARKLE_ED_PRIVATE_KEY', bucket: 'SPARKLE_FEED_BUCKET' } as const;
const SWIFTPM = ['--force-resolved-versions', '--disable-index-store'] as const;
const INPUTS: NonNullable<TargetConfiguration['inputs']> = [{ runtime: 'swift -print-target-info | plutil -extract compilerVersion raw - && xcrun --show-sdk-build-version' }, PLATFORM, { externalDependencies: [] }];
const ATTACH: TargetConfiguration = { dependsOn: ['pack--ditto'], inputs: [{ dependentTasksOutputFiles: '**/*.{dmg,zip}' }, { externalDependencies: [] }] };

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const analyzer = Effect.try({ try: () => fileURLToPath(import.meta.resolve(`${CORE}/nx-apple-analyzer`)), catch: () => new Cause.NoSuchElementError(`${PLUGIN} resolves no ${CORE} core on this host`) }).pipe(
    Effect.tap((binary) => FileSystem.FileSystem.use((fs) => fs.access(binary))),
    Effect.catchReason('PlatformError', 'NotFound', () => new Cause.NoSuchElementError(`the ${CORE} core is absent, ${BUILDER} builds it`)),
);

const templated = (at: string) => (isContainedRelativePath(at) ? [join('{workspaceRoot}', at)] : []);

const sequenced = (runs: Run['runs'], metadata: NonNullable<TargetConfiguration['metadata']>, { options, ...extra }: Partial<TargetConfiguration<Partial<Run>>> = {}): TargetConfiguration => ({
    executor: EXECUTORS.run,
    options: { runs, ...options },
    metadata,
    ...extra,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { APPCAST, ATTACH, analyzer, BUILDER, CORE, EXECUTORS, GENERATORS, INPUTS, NOTARY, Options, type Part, PLUGIN, SIGNED, SWIFTPM, sequenced, templated };
