import { createRequire } from 'node:module';
import { posix } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import type boundaries from '@nx/conformance/enforce-project-boundaries';
import { normalizePath, type ProjectGraph, type ProjectGraphProjectNode } from '@nx/devkit';
import { Array, Option, Record } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options {
    readonly layers: Readonly<Record<string, { readonly dependsOn: readonly string[]; readonly scoped?: boolean }>>;
}

// --- [SERVICES] ------------------------------------------------------------------------

const requireBoundaries: (specifier: '@nx/conformance/enforce-project-boundaries') => typeof boundaries = createRequire(import.meta.url);
const ENFORCE_BOUNDARIES = requireBoundaries('@nx/conformance/enforce-project-boundaries').default;

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeRoot = (path: string) => normalizePath(path).replace(/\/+$/u, '') || '.';

const ancestorDirs = (root: string): readonly string[] =>
    Array.unfold(Option.some(normalizeRoot(root)), (current) =>
        Option.map(current, (dir) => {
            const parent = posix.dirname(dir);
            return [dir, parent === dir ? Option.none() : Option.some(parent)] as const;
        }),
    );

const buildLayeredGraph = ({ nodes, dependencies, externalNodes }: ProjectGraph, { layers }: Options) => {
    const normalizedLayers = Record.mapEntries(layers, ({ dependsOn, scoped }, key) => [normalizeRoot(key), { dependsOn: dependsOn.map(normalizeRoot), ...(scoped !== undefined && { scoped }) }]);
    const folders = new Set([...Record.keys(normalizedLayers), ...Record.values(normalizedLayers).flatMap(({ dependsOn }) => dependsOn)]);
    const projectRoots = new Set(Record.values(nodes).map(({ data }) => normalizeRoot(data.root)));
    const classified = Record.map(nodes, (node) => {
        const chain = ancestorDirs(node.data.root);
        const layer = chain.find((dir) => folders.has(dir));
        const row = layer === undefined ? undefined : normalizedLayers[layer];
        if (layer === undefined || row === undefined) {
            return { node, layer, constraint: undefined };
        }
        const scoped = row.scoped === true;
        const scopeRoot = Array.takeWhile(chain, (dir) => dir !== layer).findLast((dir) => projectRoots.has(dir)) ?? chain[0] ?? '.';
        const sourceTag = scoped ? `scope:${scopeRoot}` : `layer:${layer}`;
        return { node, layer, constraint: { sourceTag, onlyDependOnProjectsWithTags: Array.dedupe([...row.dependsOn.map((target) => `layer:${target}`), ...(scoped ? [sourceTag] : [])]) } };
    });
    const taggedNodes = Record.map(classified, ({ node, layer, constraint }): ProjectGraphProjectNode => ({
        ...node,
        data: { ...node.data, tags: Array.dedupe([...(layer === undefined ? [] : [`layer:${layer}`]), ...(constraint === undefined ? [] : [constraint.sourceTag])]) },
    }));
    const depConstraints = Array.dedupeWith(
        Record.values(classified).flatMap(({ constraint }) => Array.fromNullishOr(constraint)),
        (left, right) => left.sourceTag === right.sourceTag,
    );
    return {
        projectGraph: { nodes: taggedNodes, dependencies: Record.map(dependencies, (edges, from) => (classified[from]?.constraint === undefined ? [] : edges)), ...(externalNodes !== undefined && { externalNodes }) },
        depConstraints,
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule<Options>({
    name: 'boundaries',
    category: 'consistency',
    description: 'Enforces folder-based layer and scoped project boundaries across the workspace.',
    implementation: (context) => {
        const { projectGraph, depConstraints } = buildLayeredGraph(context.projectGraph, context.ruleOptions);
        return ENFORCE_BOUNDARIES.implementation({ ...context, projectGraph, ruleOptions: { depConstraints } });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
