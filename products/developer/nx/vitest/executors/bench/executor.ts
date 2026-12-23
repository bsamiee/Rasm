import { join } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Policy } from '@rasm/benchmark/policy';
import { Suite } from '@rasm/benchmark/suite';
import { executor } from '@rasm/nx/executor';
import { Launch } from '@rasm/nx/launch';
import { restore } from '@rasm/nx/restore';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, FileSystem, Schema, Struct } from 'effect';
import type { ChildProcess } from 'effect/process';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { run } from '#/executors/run/executor';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        ...Struct.omit(run.options.fields, ['benchmark']),
        outputDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root where the benchmark report is written' }),
        ecosystem: executor.defaulted(Schema.NonEmptyString, 'typescript', 'Ecosystem the report names (typescript or metadata.host such as adobe)'),
        ...BenchGate.options(Policy.defaults),
        base: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Ref whose merge base with HEAD the run measures against, defaulting to the nx.json base' }),
    }).annotate({ description: 'Runs Vitest 5 benchmarks in alternating merge-base and head rounds and compares the two sides with @rasm/benchmark statistics' }),
    function* ({ config, projects, attachmentsDir, outputDir, ecosystem, base, __unparsed__, ...thresholds }, context) {
        const { root, project, nxJsonConfiguration } = context;
        const suiteName = NxWorkspace.slug(project.name);
        const gate = yield* BenchGate.open({ ecosystem, suite: suiteName, ...(outputDir !== undefined && { artifact: join(root, outputDir, `${suiteName}.json`) }), ...thresholds });
        yield* Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const batches = join(yield* fs.makeTempDirectoryScoped({ prefix: 'bench-batches-' }), 'batches.json');
            const round = Effect.fnUntraced(function* (at: string, environment: ChildProcess.CommandOptions['env']) {
                const { benchmarks = [], host } = yield* run
                    .fork({ root: at, words: __unparsed__, maxWorkers: 1, config, projects, benchmark: true, ...(attachmentsDir !== undefined && { attachmentsDir }) }, { ...environment, BENCH_BATCHES: batches })
                    .pipe(Effect.filterOrFail(Struct.get('success'), ({ terminalOutput }) => BenchmarkError.of({ _tag: 'Refused', detail: terminalOutput || 'Vitest benchmark failed' }, project.name)));
                return yield* BenchmarkError.decode(Suite, config)({ ecosystem, suite: suiteName, benchmarks, host: { platform, arch, ...host } });
            });
            const { tree, sha, environment } = yield* BenchGate.base({ root, ref: base ?? getBaseRef(nxJsonConfiguration), prepare: restore(context) });
            return yield* gate.paired({ base: () => round(tree, environment), head: () => round(root, {}), baseCommit: sha });
        }).pipe(Effect.scoped);
    },
).with(Launch);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
