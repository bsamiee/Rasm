import { posix } from 'node:path';
import { Array, type Effect, Graph, Option, String, Struct } from 'effect';
import type { CMakeTree } from '#/cmake-tree';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCHMARK_TARGETS = new Set(['benchmark::benchmark', 'benchmark::benchmark_main']);
const HOST_PACKAGES = ['Vulkan', 'CUDA', 'OpenCL', 'OpenGL'] as const;
const HOST_LINK = /(?:-framework\s+(?:Metal(?:FX)?|AppKit|UIKit)\b|\.app\/Contents\/(?:Frameworks|MacOS)\b)/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const executableTargets = ({ targets, imported }: Pick<Effect.Success<ReturnType<CMakeTree['reply']>>, 'targets' | 'imported'>, hostPackages: readonly string[] = []) => {
    const linked = [...targets, ...imported];
    const hosts = new Set<string>([...HOST_PACKAGES, ...hostPackages]);
    const ids = Array.dedupe(linked.map(Struct.get('id')));
    const positions = new Map(ids.map((id, index) => [id, index] as const));
    const indexes = (stated: readonly { readonly id?: string }[]) => stated.flatMap(({ id = '' }) => Array.fromNullishOr(positions.get(id)));
    const reaches = Graph.fromSnapshot({
        type: 'directed',
        nodes: ids.map((data, index) => ({ index, data })),
        edges: linked.flatMap((target) => Array.cartesian(indexes([target]), indexes([...(target.dependencies ?? []), ...(target.linkLibraries ?? []), ...(target.interfaceLinkLibraries ?? [])]))).map(([source, target], index) => ({ index, source, target, data: undefined })),
    });
    const reachable = (seeds: typeof linked) => new Set(reaches.pipe(Graph.dfs({ start: indexes(seeds), direction: 'incoming' }), Graph.values));
    const benchmarked = reachable(imported.filter(({ name }) => BENCHMARK_TARGETS.has(name)));
    const hosted = reachable(
        linked.filter(
            ({ name, link, files }) =>
                files.some((at) => posix.extname(at) === '.metal') || Option.exists(String.indexOf('::')(name), (end) => hosts.has(name.slice(0, end))) || HOST_LINK.test((link?.commandFragments ?? []).map(Struct.get('fragment')).join(' ')),
        ),
    );
    return Array.groupBy(
        targets.filter(({ type, abstract }) => type === 'EXECUTABLE' && abstract !== true).map(({ root, artifacts = [], id }) => ({ root, artifacts, benchmark: benchmarked.has(id), hosted: hosted.has(id) })),
        Struct.get('root'),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { executableTargets };
