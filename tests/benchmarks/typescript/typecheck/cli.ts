import { basename, dirname, join, relative } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { BenchCli } from '@rasm/testing/bench/cli';
import { Array, Effect, FileSystem, Option, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TSC = join(dirname(fileURLToPath(import.meta.resolve('@typescript/native/package.json'))), 'bin/tsc.js');
const COUNTS = { type_instantiations: /^Instantiations:\s+(?<count>\d+)$/mu, type_count: /^Types:\s+(?<count>\d+)$/mu, symbol_count: /^Symbols:\s+(?<count>\d+)$/mu } as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodeSolution = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ files: Schema.Tuple([]) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(
    BenchCli.run({
        name: 'typecheck-bench',
        description: 'Count type instantiations, types, and symbols of every TypeScript library program with a fresh build info file',
        ecosystem: 'typescript',
        project: import.meta.dirname,
        suites: ['typecheck'],
        modes: { default: 'gated', update: 'update', smoke: 'diagnostic' },
        measure: Effect.fnUntraced(function* ({ workspace }) {
            const fs = yield* FileSystem.FileSystem;
            const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-typecheck-' });
            const configs = yield* fs.glob('libs/typescript/**/tsconfig*.json', { root: workspace });
            const programs = yield* Effect.filter(
                configs.filter((config) => !config.includes('node_modules') && !config.includes('/dist/')).toSorted(),
                (config) => Effect.map(fs.readFileString(join(workspace, config)), (text) => Option.isNone(decodeSolution(text))),
            );
            return yield* Effect.forEach(programs, (config, index) =>
                run([execPath, TSC, '-p', join(workspace, config), '--extendedDiagnostics', '--pretty', 'false', '--tsBuildInfoFile', join(scratch, `${index}.tsbuildinfo`), '--outDir', join(scratch, String(index))], { cwd: workspace }).pipe(
                    Effect.map(({ stdout }) => ({
                        name: `${relative('libs/typescript', dirname(config))} ${basename(config, '.json')}`,
                        metrics: Record.getSomes(Record.map(COUNTS, (pattern) => Option.map(Option.fromNullishOr(pattern.exec(stdout)?.groups?.['count']), (count) => ({ samples: Array.of(Number(count)), unit: 'count', polarity: 'lower' as const, budget: 'instructions' as const })))),
                    })),
                ),
            );
        }, Effect.scoped),
    }).pipe(Effect.provide(layer)),
);
