import { posix, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Schema } from 'effect';
import { MsbuildAnalyzer } from '#/msbuild-analyzer';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({ dryRun: executor.dryRun, solution: Schema.NonEmptyString.annotate({ description: 'Solution file, relative to the workspace root' }), workloads: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'File pinning workload manifests, relative to the workspace root' }) }).annotate({
        description: 'Moves central package versions of a solution to the newest releases their ranges and consuming frameworks allow, and pinned workload manifests to the newest releases of their feature bands',
    }),
    function* ({ dryRun, solution, workloads }, { root }) {
        const { dotnet, binary } = yield* MsbuildAnalyzer.locate(root);
        const folder = posix.dirname(solution);
        yield* run([dotnet, binary, 'upgrade', posix.basename(solution), ...(workloads === undefined ? [] : ['--workloads', posix.relative(folder, workloads)]), ...(dryRun ? ['--dry-run'] : [])], { cwd: resolve(root, folder), env: MsbuildAnalyzer.environment, stdout: 'inherit', stderr: 'inherit' });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
