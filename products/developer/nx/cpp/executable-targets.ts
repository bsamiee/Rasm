import { posix } from 'node:path';
import { Array, type Effect, Graph, Option, Record, String, Struct } from 'effect';
import type { CMakeTree } from '#/cmake-tree';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCHMARK_TARGETS = new Set(['benchmark::benchmark', 'benchmark::benchmark_main']);
const GPU_HOST = 'metal';
const GPU_PACKAGES = new Set(['Vulkan', 'CUDA', 'OpenCL', 'OpenGL']);
const GPU_LINK = /(?:-framework\s+(?:Metal(?:FX)?|AppKit|UIKit)\b|\.app\/Contents\/(?:Frameworks|MacOS)\b)/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const executableTargets = ({ targets, imported }: Pick<Effect.Success<ReturnType<CMakeTree['reply']>>, 'targets' | 'imported'>, hostPackages: Record.ReadonlyRecord<string, string> = {}) => {
    const linked = [...targets, ...imported];
    const ids = Array.dedupe(linked.map(Struct.get('id')));
    const positions = new Map(ids.map((id, index) => [id, index] as const));
    const indexes = (stated: readonly { readonly id?: string }[]) => stated.flatMap(({ id = '' }) => Array.fromNullishOr(positions.get(id)));
    const reaches = Graph.fromSnapshot({
        type: 'directed',
        nodes: ids.map((data, index) => ({ index, data })),
        edges: linked.flatMap((target) => Array.cartesian(indexes([target]), indexes([...(target.dependencies ?? []), ...(target.linkLibraries ?? []), ...(target.interfaceLinkLibraries ?? [])]))).map(([source, target], index) => ({ index, source, target, data: undefined })),
    });
    const reachable = (seeds: typeof linked) => new Set(reaches.pipe(Graph.dfs({ start: indexes(seeds), direction: 'incoming' }), Graph.values));
    const packageOf = ({ name }: (typeof linked)[number]) => Option.map(String.indexOf('::')(name), (end) => name.slice(0, end));
    const benchmarked = reachable(imported.filter(({ name }) => BENCHMARK_TARGETS.has(name)));
    const hosts = [
        ...Record.collect(Array.groupBy(Record.toEntries(hostPackages), ([, host]) => host), (host, rows) => ({ host, reached: reachable(linked.filter((target) => Option.exists(packageOf(target), (stated) => rows.some(([held]) => held === stated)))) })),
        {
            host: GPU_HOST,
            reached: reachable(
                linked.filter(
                    (target) =>
                        target.files.some((at) => posix.extname(at) === '.metal') || Option.exists(packageOf(target), (stated) => GPU_PACKAGES.has(stated)) || GPU_LINK.test((target.link?.commandFragments ?? []).map(Struct.get('fragment')).join(' ')),
                ),
            ),
        },
    ];
    return Array.groupBy(
        targets
            .filter(({ type, abstract }) => type === 'EXECUTABLE' && abstract !== true)
            .map(({ root, artifacts = [], id }) => ({ root, artifacts, benchmark: benchmarked.has(id), host: Array.findFirst(hosts, ({ reached }) => reached.has(id)).pipe(Option.map(Struct.get('host')), Option.getOrUndefined) })),
        Struct.get('root'),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { executableTargets };
