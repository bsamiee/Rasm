import { Array, type Effect, HashSet, Option, Struct } from 'effect';
import type { CMakeTree } from '#/cmake-tree';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCHMARK_TARGETS = new Set(['benchmark::benchmark', 'benchmark::benchmark_main']);
const HOST_TARGET = /^(?:rhino_sdk_cpp|Vulkan|CUDA|OpenCL|OpenGL)::/u;
const HOST_LINK = /(?:-framework\s+(?:Metal(?:FX)?|AppKit|UIKit)\b|\.app\/Contents\/(?:Frameworks|MacOS)\b)/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const benchmarkTargets = ({ targets, imported }: Pick<Effect.Success<ReturnType<CMakeTree['reply']>>, 'targets' | 'imported'>) => {
    const linked = [...targets, ...imported];
    const dependents = Array.groupBy(
        linked.flatMap(({ id, linkLibraries = [], interfaceLinkLibraries = [] }) => [...linkLibraries, ...interfaceLinkLibraries].flatMap(({ id: dependency }) => (dependency === undefined ? [] : [{ dependency, dependent: id }]))),
        Struct.get('dependency'),
    );
    const reachable = (seeds: readonly string[]) =>
        HashSet.fromIterable(
            Array.unfold({ pending: seeds, visited: HashSet.empty<string>() }, ({ pending, visited }) =>
                Array.findFirst(pending, (id) => !HashSet.has(visited, id)).pipe(
                    Option.map((id) => {
                        const reached = HashSet.add(visited, id);
                        return [id, { pending: [...pending.filter((entry) => !HashSet.has(reached, entry)), ...(dependents[id] ?? []).map(Struct.get('dependent'))], visited: reached }] as const;
                    }),
                ),
            ),
        );
    const benchmarked = reachable(imported.filter(({ name }) => BENCHMARK_TARGETS.has(name)).map(Struct.get('id')));
    const hosted = reachable(linked.filter(({ name, link }) => HOST_TARGET.test(name) || HOST_LINK.test((link?.commandFragments ?? []).map(Struct.get('fragment')).join(' '))).map(Struct.get('id')));
    return Array.groupBy(
        targets.filter(({ type, abstract, id }) => type === 'EXECUTABLE' && abstract !== true && HashSet.has(benchmarked, id)).map(({ root, artifacts = [], id }) => ({ root, artifacts, hosted: HashSet.has(hosted, id) })),
        Struct.get('root'),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchmarkTargets };
