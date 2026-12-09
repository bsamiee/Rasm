import { createRequire } from 'node:module';
import { createConformanceRule } from '@nx/conformance';
import type boundaries from '@nx/conformance/enforce-project-boundaries';
import { paths } from '@rasm/nx/workspace/paths';
import { Array, Option, Record, Struct } from 'effect';

// --- [SERVICES] ------------------------------------------------------------------------

const requireBoundaries: (specifier: '@nx/conformance/enforce-project-boundaries') => typeof boundaries = createRequire(import.meta.url);
const ENFORCE_BOUNDARIES = requireBoundaries('@nx/conformance/enforce-project-boundaries').default;

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule<{ readonly layers: Record.ReadonlyRecord<string, { readonly dependsOn: readonly string[]; readonly scoped?: boolean }> }>({
    name: 'boundaries',
    category: 'consistency',
    description: 'Enforces folder-based layer and scoped project boundaries across the workspace.',
    implementation: (context) => {
        const { nodes, dependencies, externalNodes } = context.projectGraph;
        const rows = Record.mapEntries(context.ruleOptions.layers, ({ dependsOn, scoped = false }, key) => {
            const folder = paths.normalizeRoot(key);
            return [folder, { folder, dependsOn: dependsOn.map(paths.normalizeRoot), scoped }];
        });
        const folders = new Set([...Record.keys(rows), ...Record.values(rows).flatMap(Struct.get('dependsOn'))]);
        const projectRoots = new Set(Record.values(nodes).map(({ data }) => paths.normalizeRoot(data.root)));
        const classified = Record.map(nodes, (node) => {
            const root = paths.normalizeRoot(node.data.root);
            const chain = [root, ...paths.ancestors(root)];
            const layer = Array.findFirst(chain, (at) => folders.has(at));
            const constraint = layer.pipe(
                Option.flatMap((found) => Record.get(rows, found)),
                Option.map(({ folder, dependsOn, scoped }) => {
                    const sourceTag = scoped ? `scope:${Array.takeWhile(chain, (at) => at !== folder).findLast((at) => projectRoots.has(at)) ?? root}` : `layer:${folder}`;
                    return { sourceTag, onlyDependOnProjectsWithTags: Array.dedupe([...dependsOn.map((target) => `layer:${target}`), ...(scoped ? [sourceTag] : [])]) };
                }),
            );
            return { node: { ...node, data: { ...node.data, tags: Array.dedupe([...Option.toArray(layer).map((found) => `layer:${found}`), ...Option.toArray(constraint).map(Struct.get('sourceTag'))]) } }, constraint };
        });
        const constraints = Record.getSomes(Record.map(classified, Struct.get('constraint')));
        return ENFORCE_BOUNDARIES.implementation({
            ...context,
            projectGraph: { nodes: Record.map(classified, Struct.get('node')), dependencies: Record.map(dependencies, (edges, from) => (Record.has(constraints, from) ? edges : [])), ...(externalNodes !== undefined && { externalNodes }) },
            ruleOptions: { depConstraints: Array.dedupe(Record.values(constraints)) },
        }).then((result) => ({ ...result, severity: 'high' }));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
