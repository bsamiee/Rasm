import { execPath, platform } from 'node:process';
import type { Probe } from '@rasm/nx/benchmark/probe';
import { Sample } from '@rasm/nx/benchmark/sample';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { benchmarkDigest } from '@rasm/testing/nx/digest';
import { Hyperfine } from '@rasm/testing/nx/hyperfine';
import { WorkspaceEnv } from '@rasm/testing/nx/workspace-env';
import { Array, Effect, FileSystem, Option, Order, Predicate, Record, Schema } from 'effect';
import type { BenchmarkEntry } from '#/benchmark-entry';
import type { Context } from '#/context';
import { runProfile } from '#/runs';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CACHE_SUMMARY = 'Nx read the output from the cache instead of running the command for';

// --- [MODELS] --------------------------------------------------------------------------

const Platforms = Schema.Array(Schema.String);

// --- [OPERATIONS] ----------------------------------------------------------------------

const affectedCache = Effect.fnUntraced(function* ({ graph, nxJson, mode, profileDir }: Context, probes: ReturnType<typeof Probe.select>) {
    const fs = yield* FileSystem.FileSystem;
    const leafs = probes.filter((probe): probe is Extract<(typeof probes)[number], { readonly _tag: 'LeafSource' }> => Predicate.isTagged(probe, 'LeafSource'));
    const supported = leafs.filter(({ project }) => Option.match(Schema.decodeUnknownOption(Platforms)(graph.nodes[project]?.data.metadata?.['platforms']), { onNone: () => true, onSome: (platforms) => platforms.includes(platform) }));
    yield* Effect.filterOrFail(
        Effect.succeed(supported),
        (selected) => selected.some(({ ecosystem }) => ecosystem === 'typescript'),
        () => NxError.of({ _tag: 'Missing', expected: 'supported leaf cache workloads including TypeScript' }, 'cache:affected'),
    );
    const pairs = yield* Effect.forEach(
        supported,
        Effect.fnUntraced(function* ({ project, file, ecosystem }) {
            const target = yield* Array.findFirst(Record.toEntries(graph.nodes[project]?.data.targets ?? {}).toSorted(Order.mapInput(Order.String, ([name]) => name)), ([name, { cache, executor }]) => cache === true && executor !== 'nx:noop' && /^(?:check|build)(?:--|$)/u.test(name)).pipe(
                Option.map(([name]) => name),
                Effect.fromOption,
                Effect.mapError(() => NxError.of({ _tag: 'Missing', expected: `cacheable build or check for ${project}` }, 'cache:affected')),
            );
            const workspaceDir = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-affected-workspace-' });
            const cacheDir = yield* fs.makeTempDirectoryScoped({ prefix: 'nx-bench-affected-cache-' });
            const variables = { NX_DAEMON: 'false', NX_WORKSPACE_DATA_DIRECTORY: workspaceDir, NX_CACHE_DIRECTORY: cacheDir, NX_SKIP_REMOTE_CACHE: 'true', NX_DISABLE_REMOTE_CACHE: 'true', NX_SKIP_NX_CACHE: 'false', NX_DISABLE_NX_CACHE: 'false', FORCE_COLOR: '0' };
            const args = [
                'affected',
                '-t',
                target,
                `--files=${file}`,
                `--exclude=${Record.keys(graph.nodes)
                    .filter((name) => name !== project)
                    .join(',')}`,
                '--exclude-task-dependencies',
                '--output-style=static',
            ];

            yield* run([execPath, WorkspaceEnv.nx, ...args.filter((arg) => arg !== '--exclude-task-dependencies')], { env: WorkspaceEnv.clean(variables), extendEnv: false });
            const measure = Effect.fnUntraced(function* (outcome: 'hit' | 'miss', command: readonly string[]) {
                const name = `cache:affected:${ecosystem}:${outcome}`;
                const measured = yield* Hyperfine.run<never, never>({
                    args: command,
                    runs: runProfile(mode).affected,
                    variables,
                    traced: { graph, nxJson },
                    ...(profileDir !== undefined && { profileDir }),
                    label: name,
                    verify: (stdout: string) => {
                        const completed = stdout.includes(`Successfully ran target ${target} for project ${project}`);
                        const expectedCache = outcome === 'hit' ? stdout.includes(`${CACHE_SUMMARY} 1 out of 1 tasks.`) : !stdout.includes(CACHE_SUMMARY);
                        return completed && expectedCache
                            ? Effect.succeed(benchmarkDigest(`${project}:${target}:${file}:${outcome}`))
                            : Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'affected terminal outcome', expected: `${project}:${target} ${outcome === 'hit' ? 'one local cache hit' : 'cache miss'}`, actual: stdout }, 'cache:affected'));
                    },
                });
                const trace = yield* Effect.fromOption(measured.trace, () => NxError.of({ _tag: 'Missing', expected: 'affected task cache trace' }, name));
                yield* Effect.when(NxError.of({ _tag: 'Mismatch', field: 'task cache trace', expected: `${outcome === 'hit' ? 1 : 0}/1 cache hits`, actual: `${trace.cacheHits}/${trace.cacheableCount}` }, name), Effect.succeed(trace.cacheableCount !== 1 || trace.cacheHits !== (outcome === 'hit' ? 1 : 0)));
                return {
                    sample: Sample.of(measured.wallClockSamples),
                    entry: { name, digest: measured.digest, metrics: Hyperfine.metrics(measured, { cache_hits: { samples: [trace.cacheHits], polarity: outcome === 'hit' ? 'higher' : 'lower', budget: 'ceiling' }, cacheable_count: { samples: [trace.cacheableCount], budget: 'ceiling' } }) } satisfies BenchmarkEntry,
                };
            });
            const [hit, miss] = yield* Effect.all([measure('hit', args), measure('miss', [...args, '--skip-nx-cache'])]);
            const comparison = hit.sample.compare(miss.sample);
            yield* Effect.when(
                NxError.of({ _tag: 'Refused', detail: 'cache hit and miss timing did not separate', findings: [`hit=${comparison.baselineMedian}s`, `miss=${comparison.candidateMedian}s`, `p=${comparison.pValue}`] }, 'cache:affected'),
                Effect.succeed(mode !== 'smoke' && mode !== 'profile' && ecosystem === 'typescript' && (comparison.shift <= 0 || comparison.pValue >= 0.01)),
            );
            return [hit.entry, miss.entry];
        }, Effect.scoped),
    );
    return Array.flatten(pairs);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { affectedCache };
