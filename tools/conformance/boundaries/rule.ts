import { posix } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import boundaries from '@nx/conformance/enforce-project-boundaries';
import type { ProjectGraph, ProjectGraphProjectNode } from '@nx/devkit';
import { Array, Option, Record } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options {
    readonly layers: Readonly<Record<string, { readonly dependsOn: readonly string[]; readonly scoped?: boolean }>>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const layerGraph = ({ nodes, dependencies }: ProjectGraph, { layers }: Options) => {
    const folders = new Set([...Record.keys(layers), ...Record.values(layers).flatMap(({ dependsOn }) => dependsOn)]);
    const roots = new Set(Record.values(nodes).map(({ data }) => data.root));
    const outermost = (root: string, folder: string) => Array.takeWhile(ancestorDirectories(posix.join(root, '*')), (at) => at !== folder).findLast((at) => roots.has(at)) ?? root;
    const constrain = (root: string, folder: string) =>
        Option.map(Record.get(layers, folder), ({ dependsOn, scoped = false }) => {
            const tag = scoped ? `scope:${outermost(root, folder)}` : `layer:${folder}`;
            return { tag, allowed: [...dependsOn.map((target) => `layer:${target}`), ...(scoped ? [tag] : [])] };
        });
    const placed = Record.map(nodes, (node) => {
        const layer = Array.findFirst(ancestorDirectories(posix.join(node.data.root, '*')), (at) => folders.has(at));
        return { node, layer, source: Option.flatMap(layer, (folder) => constrain(node.data.root, folder)) };
    });
    const marked = Record.map(placed, ({ node, layer, source }): ProjectGraphProjectNode => ({
        ...node,
        data: { ...node.data, tags: [...(node.data.tags ?? []), ...Array.dedupe([...Option.toArray(layer).map((folder) => `layer:${folder}`), ...Option.toArray(source).map(({ tag }) => tag)])] },
    }));
    const bounded = new Set(Record.keys(Record.filter(placed, ({ source }) => Option.isSome(source))));
    const coupled = Record.map(dependencies, (edges, from) => (bounded.has(from) ? edges : []));
    const depConstraints = Record.collect(
        Record.fromIterableWith(Array.getSomes(Record.values(placed).map(({ source }) => source)), ({ tag, allowed }) => [tag, allowed]),
        (sourceTag, onlyDependOnProjectsWithTags) => ({ sourceTag, onlyDependOnProjectsWithTags }),
    );
    return { projectGraph: { nodes: marked, dependencies: coupled, externalNodes: {} }, depConstraints };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule<Options>({
    name: 'boundaries',
    category: 'consistency',
    description:
        'Holds every dependency between projects to the folder layers its options name through enforce-project-boundaries: the deepest named folder holding a project sets its layer, a project in a layer with a dependsOn row depends only on projects in the layers that row lists, and a scoped layer lets it also depend on the projects of its outermost project in that folder; the edges of projects in no layer with a dependsOn row pass',
    implementation: (context) => {
        const { projectGraph, depConstraints } = layerGraph(context.projectGraph, context.ruleOptions);
        return boundaries.default.implementation({ ...context, projectGraph, ruleOptions: { depConstraints } });
    },
});
