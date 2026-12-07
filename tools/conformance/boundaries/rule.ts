import { createRequire } from 'node:module';
import { createConformanceRule } from '@nx/conformance';
import type boundaries from '@nx/conformance/enforce-project-boundaries';
import type { ProjectGraph, ProjectGraphProjectNode } from '@nx/devkit';
import { paths } from '@rasm/nx/paths';
import { Array, Option, Record } from 'effect';
import { ancestorDirectories } from '#/directories';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options {
    readonly layers: Record.ReadonlyRecord<string, { readonly dependsOn: readonly string[]; readonly scoped?: boolean }>;
}

// --- [SERVICES] ------------------------------------------------------------------------

const requireBoundaries: (specifier: '@nx/conformance/enforce-project-boundaries') => typeof boundaries = createRequire(import.meta.url);
const ENFORCE_BOUNDARIES = requireBoundaries('@nx/conformance/enforce-project-boundaries').default;

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildLayeredGraph = ({ nodes, dependencies, externalNodes }: ProjectGraph, { layers }: Options) => {
    const normalizedLayers = Record.mapEntries(layers, ({ dependsOn, scoped }, key) => [paths.normalizeRoot(key), { dependsOn: dependsOn.map(paths.normalizeRoot), ...(scoped !== undefined && { scoped }) }]);
    const folders = new Set([...Record.keys(normalizedLayers), ...Record.values(normalizedLayers).flatMap(({ dependsOn }) => dependsOn)]);
    const projectRoots = new Set(Record.values(nodes).map(({ data }) => paths.normalizeRoot(data.root)));
    const classified = Record.map(nodes, (node) => {
        const chain = ancestorDirectories(node.data.root);
        const layer = chain.find((directory) => folders.has(directory));
        const constraint = Option.fromUndefinedOr(layer).pipe(
            Option.flatMap((found) => Option.fromUndefinedOr(normalizedLayers[found]).pipe(Option.map((row) => ({ found, row })))),
            Option.map(({ found, row }) => {
                const scoped = row.scoped === true;
                const scopeRoot = Array.takeWhile(chain, (directory) => directory !== found).findLast((directory) => projectRoots.has(directory)) ?? chain[0] ?? '.';
                const sourceTag = scoped ? `scope:${scopeRoot}` : `layer:${found}`;
                return { sourceTag, onlyDependOnProjectsWithTags: Array.dedupe([...row.dependsOn.map((target) => `layer:${target}`), ...(scoped ? [sourceTag] : [])]) };
            }),
            Option.getOrUndefined,
        );
        return { node, layer, constraint };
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
