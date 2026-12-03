import { createConformanceRule } from '@nx/conformance';
import boundaries from '@nx/conformance/enforce-project-boundaries';
import { DependencyType } from '@nx/devkit';
import { findMatchingProjects } from '@nx/devkit/internal';
import { above, below, inside } from '@rasm/nx/inference';
import { Array, Option, Order, Record, Result, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options {
    readonly layers: Readonly<Record<string, { readonly dependsOn: readonly string[]; readonly scoped?: boolean }>>;
    readonly inferredImplicitDependenciesFrom?: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LENGTH = Order.mapInput(Order.Number, (path: string) => path.length);
const isNxDependency = Schema.is(Schema.Enum(DependencyType));

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule<Options>({
    name: 'project-boundaries',
    category: 'consistency',
    description: 'Enforces workspace folder layers and scopes for code dependencies.',
    implementation: ({ projectGraph, ruleOptions: { layers, inferredImplicitDependenciesFrom = [] }, ...context }) => {
        const folders = Array.sort(Array.dedupe([...Record.keys(layers), ...Record.values(layers).flatMap(({ dependsOn }) => dependsOn)]), Order.flip(LENGTH));
        const roots = new Set(Object.values(projectGraph.nodes).map(({ data }) => data.root));
        const placed = Record.map(projectGraph.nodes, ({ data: { root } }) => {
            const folder = folders.find((candidate) => inside(candidate)(root));
            const policy = folder === undefined ? undefined : Option.getOrUndefined(Record.get(layers, folder));
            const scope = folder !== undefined && policy?.scoped === true ? (above(root).findLast((other) => roots.has(other) && below(folder)(other)) ?? root) : undefined;
            return { folder, policy, scope };
        });
        const nodes = Record.map(projectGraph.nodes, (node, name) => {
            const folder = placed[name]?.folder;
            const scope = placed[name]?.scope;
            return { ...node, data: { ...node.data, tags: ['workspace-project', ...Option.toArray(Option.fromUndefinedOr(folder)).map((path) => `layer:${path}`), ...Option.toArray(Option.fromUndefinedOr(scope)).map((path) => `scope:${path}`)] } };
        });
        const constraints = Array.filterMap(Object.values(placed), ({ folder, policy, scope }) =>
            policy === undefined ? Result.failVoid : Result.succeed({ sourceTag: scope === undefined ? `layer:${folder}` : `scope:${scope}`, onlyDependOnProjectsWithTags: [...policy.dependsOn.map((path) => `layer:${path}`), ...Option.toArray(Option.fromUndefinedOr(scope)).map((path) => `scope:${path}`)] }),
        );
        const depConstraints = Array.dedupeWith(constraints, (left, right) => left.sourceTag === right.sourceTag);
        const inferred = new Set(findMatchingProjects([...inferredImplicitDependenciesFrom], projectGraph.nodes));
        const dependencies = Record.map(projectGraph.dependencies, (edges, project) =>
            placed[project]?.policy === undefined ? [] : edges.filter(({ type, target }) => isNxDependency(type) && (type !== DependencyType.implicit || (inferred.has(project) && projectGraph.nodes[project]?.data.implicitDependencies?.includes(target) !== true))),
        );
        return boundaries.default.implementation({ ...context, projectGraph: { ...projectGraph, nodes, dependencies }, ruleOptions: { depConstraints } });
    },
});
