import { createRequire } from 'node:module';
import { createConformanceRule } from '@nx/conformance';
import type boundaries from '@nx/conformance/enforce-project-boundaries';
import { DependencyType } from '@nx/devkit';
import { paths } from '@rasm/nx/workspace/paths';
import { Array, Option, Record, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EPHEMERAL_TAG = /^(?:layer|scope):/u;
const UNCONSTRAINED_TAG = 'layer:__unconstrained';
const PUBLIC_PRIVATE_CONSTRAINT = { sourceTag: 'npm:public', notDependOnProjectsWithTags: ['npm:private'] };

// --- [SERVICES] ------------------------------------------------------------------------

const requireBoundaries: (specifier: '@nx/conformance/enforce-project-boundaries') => typeof boundaries = createRequire(import.meta.url);
const ENFORCE_BOUNDARIES = requireBoundaries('@nx/conformance/enforce-project-boundaries').default;

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule<{
    readonly layers: Record.ReadonlyRecord<
        string,
        {
            readonly dependsOn: readonly string[];
            readonly notDependsOn?: readonly string[];
            readonly scoped?: boolean;
        }
    >;
    readonly depConstraints?: readonly {
        readonly sourceTag?: string;
        readonly allSourceTags?: readonly string[];
        readonly onlyDependOnProjectsWithTags?: readonly string[];
        readonly notDependOnProjectsWithTags?: readonly string[];
    }[];
}>({
    name: 'boundaries',
    category: 'consistency',
    description: 'Enforces folder-based layer, sub-layer deny, scoped project, visibility, and workspace-wide circular dependency boundaries.',
    implementation: (context) => {
        const { nodes, dependencies, externalNodes } = context.projectGraph;
        const rows = Record.mapEntries(context.ruleOptions.layers, ({ dependsOn, notDependsOn = [], scoped = false }, key) => {
            const folder = paths.normalizeRoot(key);
            return [folder, { folder, dependsOn: dependsOn.map(paths.normalizeRoot), notDependsOn: notDependsOn.map(paths.normalizeRoot), scoped }];
        });
        const folders = new Set([...Record.keys(rows), ...Record.values(rows).flatMap(({ dependsOn, notDependsOn }) => [...dependsOn, ...notDependsOn])]);
        const folderList = [...folders];
        const expandLayer = (target: string): readonly string[] => folderList.filter((folder) => folder === target || folder.startsWith(`${target}/`)).map((folder) => `layer:${folder}`);
        const projectRoots = new Set(Record.values(nodes).map(({ data }) => paths.normalizeRoot(data.root)));
        const classified = Record.map(nodes, (node) => {
            const root = paths.normalizeRoot(node.data.root);
            const chain = [root, ...paths.ancestors(root)];
            const layer = Array.findFirst(chain, (at) => folders.has(at));
            const constraint = layer.pipe(
                Option.flatMap((found) => Record.get(rows, found)),
                Option.map(({ folder, dependsOn, notDependsOn, scoped }) => {
                    const sourceTag = scoped ? `scope:${Array.takeWhile(chain, (at) => at !== folder).findLast((at) => projectRoots.has(at)) ?? root}` : `layer:${folder}`;
                    const denied = Array.dedupe(notDependsOn.flatMap(expandLayer));
                    return {
                        sourceTag,
                        onlyDependOnProjectsWithTags: Array.dedupe([...dependsOn.flatMap(expandLayer), ...(scoped ? [sourceTag] : [])]),
                        ...(denied.length > 0 && { notDependOnProjectsWithTags: denied }),
                    };
                }),
            );
            const preservedTags = (node.data.tags ?? []).filter((tag) => !EPHEMERAL_TAG.test(tag));
            const ephemeralTags = [...Option.toArray(layer).map((found) => `layer:${found}`), ...Option.match(constraint, { onNone: () => [UNCONSTRAINED_TAG], onSome: ({ sourceTag }) => [sourceTag] })];
            return { node: { ...node, data: { ...node.data, tags: Array.dedupe([...preservedTags, ...ephemeralTags]) } }, constraint };
        });
        const constraints = Record.getSomes(Record.map(classified, Struct.get('constraint')));
        const extraConstraints = (context.ruleOptions.depConstraints ?? []).flatMap(({ sourceTag, allSourceTags, onlyDependOnProjectsWithTags, notDependOnProjectsWithTags }) => {
            const targets = {
                ...(onlyDependOnProjectsWithTags !== undefined && { onlyDependOnProjectsWithTags: [...onlyDependOnProjectsWithTags] }),
                ...(notDependOnProjectsWithTags !== undefined && { notDependOnProjectsWithTags: [...notDependOnProjectsWithTags] }),
            };
            return Option.fromUndefinedOr(allSourceTags).pipe(
                Option.map((tags) => [{ allSourceTags: [...tags], ...targets }]),
                Option.orElse(() => Option.map(Option.fromUndefinedOr(sourceTag), (tag) => [{ sourceTag: tag, ...targets }])),
                Option.getOrElse(() => []),
            );
        });
        return ENFORCE_BOUNDARIES.implementation({
            ...context,
            projectGraph: {
                nodes: Record.map(classified, Struct.get('node')),
                dependencies: Record.map(dependencies, (edges, from) => (Record.has(constraints, from) ? edges : edges.map((edge) => (nodes[edge.target]?.type === 'app' ? { ...edge, type: DependencyType.implicit } : edge)))),
                ...(externalNodes !== undefined && { externalNodes }),
            },
            ruleOptions: {
                depConstraints: Array.dedupe([...Record.values(constraints), { sourceTag: UNCONSTRAINED_TAG, onlyDependOnProjectsWithTags: ['*'] }, PUBLIC_PRIVATE_CONSTRAINT, ...extraConstraints]),
            },
        }).then((result) => ({ ...result, severity: 'high' }));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
