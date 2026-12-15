import { basename, dirname, join, relative } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { BenchCli } from '@rasm/bench/cli';
import { run } from '@rasm/process/child/run';
import compiler from '@typescript/native/package.json' with { type: 'json' };
import { Array, Effect, FileSystem, Option, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const modes = { default: 'gated', update: 'update', smoke: 'diagnostic' } as const;
const TSC = fileURLToPath(new URL(compiler.bin.tsc, import.meta.resolve('@typescript/native/package.json')));
const COUNTS = { type_instantiations: /^Instantiations:\s+(?<count>\d+)$/mv, type_count: /^Types:\s+(?<count>\d+)$/mv, symbol_count: /^Symbols:\s+(?<count>\d+)$/mv } as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodeSolution = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ files: Schema.Tuple([]) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        BenchCli.make({
            project: import.meta.dirname,
            name: 'typecheck-bench',
            description: 'Count type instantiations, types, and symbols of every TypeScript library program with a fresh build info file',
            ecosystem: 'typescript',
            suites: ['typecheck'],
            modes,
            measure: Effect.fnUntraced(function* ({ workspace }) {
                const fs = yield* FileSystem.FileSystem;
                const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-typecheck-' });
                const configs = yield* fs.glob(['libs/typescript/**/tsconfig*.json', '!**/{node_modules,dist}/**', '!**/tsconfig.base.json'], { root: workspace });
                const programs = yield* Effect.filter(configs, (config) => Effect.map(fs.readFileString(join(workspace, config)), (text) => Option.isNone(decodeSolution(text))));
                return yield* Effect.forEach(programs, (config, index) =>
                    run([execPath, TSC, '-p', join(workspace, config), '--extendedDiagnostics', '--pretty', 'false', '--tsBuildInfoFile', join(scratch, `${index}.tsbuildinfo`), '--outDir', join(scratch, String(index))], { cwd: workspace }).pipe(
                        Effect.map(({ stdout }) => ({
                            name: `${relative('libs/typescript', dirname(config))} ${basename(config, '.json')}`,
                            metrics: Record.getSomes(Record.map(COUNTS, (pattern) => Option.map(Option.fromNullishOr(pattern.exec(stdout)?.groups?.['count']), (count) => ({ samples: Array.of(Number(count)), unit: 'count', budget: 'instructions' as const, sampling: 'exact' as const })))),
                        })),
                    ),
                );
            }, Effect.scoped),
        }).pipe(Effect.provide(layer)),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
