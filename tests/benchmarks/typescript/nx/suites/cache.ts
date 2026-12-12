import { NxError } from '@rasm/nx/errors';
import { benchmarkDigest } from '@rasm/testing/nx/digest';
import { Invalidation } from '@rasm/testing/nx/invalidation';
import { ProbeFixture } from '@rasm/testing/nx/probe';
import { Array, Effect, Predicate } from 'effect';
import type { BenchmarkEntry } from '#/benchmark-entry';
import type { Context } from '#/context';
import { affectedCache } from '#/suites/affected-cache';
import { compileCache } from '#/suites/compile-cache';
import { configCache } from '#/suites/config-cache';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MIN_LEAF_CACHE_HIT_RATE = 95;

// --- [COMPOSITION] ---------------------------------------------------------------------

const cacheSuite = {
    name: 'cache',
    run: Effect.fnUntraced(function* (context: Context) {
        const probes = yield* ProbeFixture.select(context.graph);
        const invalidation = yield* Invalidation.evaluate(context.graph, context.nxJson, probes);
        const findings = [
            ...invalidation.results.flatMap(({ probe, falseInvalidations }) => falseInvalidations.map(({ taskId, reason }) => `${probe.file}: ${taskId}: ${reason}`)),
            ...Array.fromNullishOr(invalidation.readmeAffectedTasks > 0 ? `README invalidated ${invalidation.readmeAffectedTasks} cacheable tasks` : undefined),
            ...Array.fromNullishOr(invalidation.minLeafCacheHitRatePct < MIN_LEAF_CACHE_HIT_RATE ? `leaf hit rate ${invalidation.minLeafCacheHitRatePct}% < ${MIN_LEAF_CACHE_HIT_RATE}%` : undefined),
            ...invalidation.results.filter(({ probe, totalTasks, affectedTasks }) => totalTasks === 0 || (Predicate.isTagged(probe, 'LeafSource') && affectedTasks === 0)).map(({ probe }) => `${probe.file}: empty task selection`),
        ];
        if (Array.isReadonlyArrayNonEmpty(findings)) {
            return yield* NxError.of({ _tag: 'Refused', detail: 'cache invalidation invariant failed', ...(Array.isReadonlyArrayNonEmpty(findings) && { findings }) }, 'cache:invalidation-matrix');
        }
        const config = yield* configCache(context);
        const nodeCompileCacheFiles = yield* compileCache();
        const affectedCacheEntries = yield* affectedCache(context, probes);
        const benchmarks: readonly BenchmarkEntry[] = [
            {
                name: 'cache:invalidation-matrix',
                digest: benchmarkDigest(invalidation.results.map(({ probe, affectedTasks, totalTasks }) => `${probe._tag}:${probe.file}:${affectedTasks}/${totalTasks}`).join('\n')),
                metrics: {
                    total_false_invalidations: { samples: [invalidation.totalFalseInvalidations], budget: 'zero-tolerance' },
                    readme_affected_tasks: { samples: [invalidation.readmeAffectedTasks], budget: 'zero-tolerance' },
                    min_leaf_cache_hit_rate_pct: { samples: [invalidation.minLeafCacheHitRatePct], unit: '%', polarity: 'higher', budget: 'ceiling' },
                },
            },
            {
                name: 'cache:node-compile-cache',
                digest: benchmarkDigest('compile-cache:populated'),
                metrics: {
                    node_compile_cache_files: { samples: [nodeCompileCacheFiles], budget: 'ceiling' },
                    missing_compile_cache: { samples: [nodeCompileCacheFiles > 0 ? 0 : 1], budget: 'zero-tolerance' },
                },
            },
            config.entry,
            ...affectedCacheEntries,
        ];
        return { benchmarks, details: { invalidation, configurations: config.configurations, nodeCompileCacheFiles } };
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { cacheSuite };
