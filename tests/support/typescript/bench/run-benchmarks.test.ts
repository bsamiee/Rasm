import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { ConfigProvider, Effect, FileSystem, Stdio } from 'effect';
import { describe, expect, it } from 'vitest';
import { runBenchmarks } from '#/run-benchmarks';

// --- [TESTS] ---------------------------------------------------------------------------

describe(runBenchmarks, () => {
    it('writes its reports below the folder the environment names', async () => {
        expect.hasAssertions();

        const reportExists = Effect.gen(function* () {
            const files = yield* FileSystem.FileSystem;
            const folder = yield* files.makeTempDirectoryScoped();
            yield* runBenchmarks({ project: import.meta.dirname, ecosystem: 'sample', modes: ['profile'], suites: { hot: () => Effect.succeed([{ name: 'hot', metrics: { wall_ns: { samples: [5], unit: 'ns' } } }]) } }).pipe(
                Effect.provide([Stdio.layerTest({ args: Effect.succeed(['--suite', 'hot']) }), ConfigProvider.layer(ConfigProvider.fromUnknown({ ARTIFACTS_DIR: folder }))]),
            );
            return yield* files.exists(join(folder, 'bench', 'sample', 'hot.json'));
        }).pipe(Effect.scoped, Effect.provide(layer));

        await expect(Effect.runPromise(reportExists)).resolves.toBe(true);
    });
});
