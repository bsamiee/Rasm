import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import type { ProjectConfiguration, TargetConfiguration } from '@nx/devkit';
import { executors, PLATFORM, type Verbs } from '@rasm/nx/inference';
import { Cause, Effect, FileSystem, Schema } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import collection from '#/executors.json' with { type: 'json' };
import generated from '#/generators.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

interface Part {
    readonly root: string;
    readonly name: string;
    readonly file: string;
    readonly technology: string;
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { ATTACH, analyzer, BUILDER, CORE, EXECUTORS, GENERATORS, INPUTS, Options, type Part, PLUGIN, templated };
