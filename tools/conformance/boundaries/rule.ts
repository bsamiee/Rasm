import { createConformanceRule } from '@nx/conformance';
import boundaries from '@nx/conformance/enforce-project-boundaries';
import { DependencyType, type ProjectGraph, type ProjectGraphProjectNode } from '@nx/devkit';
import { Array, Option, Order, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYERS: Readonly<Record<string, string>> = { libs: 'library', products: 'product', plugins: 'plugin', tests: 'test', tools: 'tool' };
const OPEN = new Set(['layer:workspace', 'layer:test', 'layer:support']);
const CODED: ReadonlySet<string> = new Set([DependencyType.static, DependencyType.dynamic]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const layer = ({ data: { root } }: ProjectGraphProjectNode) => {
    const [top = '', group = ''] = root.split('/');
    return top === 'tests' && group === 'support' ? 'layer:support' : `layer:${LAYERS[top] ?? 'workspace'}`;
};

const tagged = ({ nodes, dependencies }: ProjectGraph): ProjectGraph => {
    const roots = Record.values(nodes).map(({ data }) => data.root);
    const owner = (root: string, top: string) => {
        const containing = roots.filter((other) => other.startsWith(`${top}/`) && (root === other || root.startsWith(`${other}/`)));
        return Array.isReadonlyArrayNonEmpty(containing)
            ? Array.min(
                  containing,
                  Order.mapInput(Order.Number, (at: string) => at.length),
              )
            : root;
    };
    const product = (node: ProjectGraphProjectNode) => (['layer:product', 'layer:plugin'].includes(layer(node)) ? [`product:${owner(node.data.root, node.data.root.split('/')[0] ?? '')}`] : []);
    const marked = Record.map(nodes, (node): ProjectGraphProjectNode => ({ ...node, data: { ...node.data, tags: [...(node.data.tags ?? []), layer(node), ...product(node)] } }));
    const coupled = Record.map(dependencies, (edges, source) => (OPEN.has(Option.getOrElse(Option.map(Record.get(marked, source), layer), () => 'layer:workspace')) ? [] : edges.filter(({ type }) => CODED.has(type))));
    return { nodes: marked, dependencies: coupled, externalNodes: {} };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule({
    name: 'boundaries',
    category: 'consistency',
    description:
        'Holds every code dependency between projects to the layers of the workspace layout through enforce-project-boundaries: libraries depend on libraries and test support, tools on libraries, and each product or plugin on libraries, test support, and its own projects, never another product; implicit edges, which project files other than the source declare, and the edges of tests and workspace projects pass',
    implementation: (context) => {
        const projectGraph = tagged(context.projectGraph);
        const products = Array.dedupe(Record.values(projectGraph.nodes).flatMap(({ data }) => (data.tags ?? []).filter((tag) => tag.startsWith('product:'))));
        return boundaries.default.implementation({
            ...context,
            projectGraph,
            ruleOptions: {
                depConstraints: [
                    ...[...OPEN].map((sourceTag) => ({ sourceTag, onlyDependOnProjectsWithTags: ['*'] })),
                    { sourceTag: 'layer:tool', onlyDependOnProjectsWithTags: ['layer:library'] },
                    { sourceTag: 'layer:library', onlyDependOnProjectsWithTags: ['layer:library', 'layer:support'] },
                    ...products.map((sourceTag) => ({ sourceTag, onlyDependOnProjectsWithTags: ['layer:library', 'layer:support', sourceTag] })),
                ],
            },
        });
    },
});
