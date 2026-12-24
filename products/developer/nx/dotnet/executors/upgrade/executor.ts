import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Effect, FileSystem, Option, Schema } from 'effect';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({ dryRun: executor.dryRun, solution: Schema.NonEmptyString.annotate({ description: 'Solution file, relative to the workspace root' }), workloads: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'File pinning workload manifests, relative to the workspace root' }) }).annotate({
        description:
            'Moves central package versions of a solution to the newest releases their ranges and consuming frameworks allow, and pinned workload manifests to the newest releases of their feature bands, then removes the compiler cache ROSLYN_CACHE_PATH names, whose every key a moved compiler or analyzer changes',
    }),
    function* ({ dryRun, solution, workloads }, { root }) {
        const { dotnet, binary } = yield* MsbuildAnalyzer.locate(root);
        yield* run([dotnet, binary, 'upgrade', solution, ...(workloads === undefined ? [] : ['--workloads', workloads]), ...(dryRun ? ['--dry-run'] : [])], { cwd: root, env: MsbuildAnalyzer.environment, stdout: 'inherit', stderr: 'inherit' });
        const [fs, cache] = yield* Effect.all([FileSystem.FileSystem, MsbuildAnalyzer.compilerCache]);
        yield* Effect.forEach(dryRun ? [] : Option.toArray(cache), (at) => fs.remove(at, { recursive: true, force: true }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
