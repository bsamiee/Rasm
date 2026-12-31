import { createRequire } from 'node:module';
import { posix } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import type boundaries from '@nx/conformance/enforce-project-boundaries';
import { DependencyType } from '@nx/devkit';
import { checkCircularPath, fileDataDepTarget } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Equal, Filter, Option, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PUBLIC_PRIVATE_CONSTRAINT: DepConstraint = { sourceTag: 'npm:public', notDependOnProjectsWithTags: ['npm:private'] };
const RULE_TAG = /^(?:layer|scope):/v;

// --- [TYPES] ---------------------------------------------------------------------------

type DepConstraint = NonNullable<Parameters<typeof boundaries.default.implementation>[0]['ruleOptions']['depConstraints']>[number];

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCompilerDependencies = Schema.decodeUnknownOption(Schema.Array(Schema.String));
const requireBoundaries: (specifier: '@nx/conformance/enforce-project-boundaries') => typeof boundaries = createRequire(import.meta.url);

// --- [COMPOSITION] ---------------------------------------------------------------------

const ENFORCE_BOUNDARIES = requireBoundaries('@nx/conformance/enforce-project-boundaries').default;

const rule = createConformanceRule<{ readonly layers: Record.ReadonlyRecord<string, { readonly dependsOn: readonly string[]; readonly notDependsOn?: readonly string[]; readonly scoped?: boolean; readonly allowApps?: boolean }>; readonly depConstraints?: readonly DepConstraint[] }>({
    name: 'boundaries',
    category: 'consistency',
    description: 'Enforces folder-based layer, sub-layer deny, scoped project, visibility, and workspace-wide circular dependency boundaries.',
    implementation: (context) => {
        const { nodes, dependencies } = context.projectGraph;
        const layerTag = (root: string) => `layer:${root}`;
        const unconstrained = { sourceTag: layerTag(''), onlyDependOnProjectsWithTags: ['*'] };
        const rows = Record.mapEntries(context.ruleOptions.layers, ({ dependsOn, notDependsOn = [], ...row }, key) => [NxWorkspace.normalizeRoot(key), { ...row, dependsOn: dependsOn.map(NxWorkspace.normalizeRoot), notDependsOn: notDependsOn.map(NxWorkspace.normalizeRoot) }]);
        const folders = Array.dedupe([...Record.keys(rows), ...Record.values(rows).flatMap(({ dependsOn, notDependsOn }) => [...dependsOn, ...notDependsOn])]);
        const layersIn = (targets: readonly string[]) => folders.filter((folder) => targets.some((target) => NxWorkspace.isContained(posix.relative(target, folder)))).map(layerTag);
        const projectRoots = new Set(Record.values(nodes).map(({ data }) => NxWorkspace.normalizeRoot(data.root)));
        const classified = Record.map(nodes, (node) => {
            const root = NxWorkspace.normalizeRoot(node.data.root);
            const chain = NxWorkspace.ancestorsOrSelf(root);
            const layer = chain.find((folder) => folders.includes(folder));
            const row = layer === undefined ? undefined : rows[layer];
            const scope = row?.scoped === true ? [`scope:${chain.findLast((folder) => projectRoots.has(folder) && NxWorkspace.isContained(posix.relative(layer ?? '', folder))) ?? root}`] : [];
            const constraint: DepConstraint = row === undefined ? unconstrained : { sourceTag: scope[0] ?? layerTag(layer ?? ''), onlyDependOnProjectsWithTags: [...layersIn(row.dependsOn), ...scope], ...(row.notDependsOn.length > 0 && { notDependOnProjectsWithTags: layersIn(row.notDependsOn) }) };
            const tags = Array.dedupe([...(node.data.tags ?? []).filter((tag) => !RULE_TAG.test(tag)), ...(layer === undefined ? [] : [layerTag(layer)]), ...scope, ...(row === undefined ? [unconstrained.sourceTag] : [])]);
            return { node: { ...node, data: { ...node.data, tags } }, constraint, allowApps: row === undefined || row.allowApps === true };
        });
        const depConstraints = Array.dedupeWith([...Record.values(classified).map(Struct.get('constraint')), PUBLIC_PRIVATE_CONSTRAINT, ...(context.ruleOptions.depConstraints ?? [])], Equal.equals);
        const edgesByOrigin = Record.map(dependencies, (edges, source) => {
            const compilers = new Set(Option.getOrElse(decodeCompilerDependencies(nodes[source]?.data.metadata?.['compilerDependencies']), Array.empty<string>));
            return Array.partition(
                edges,
                Filter.fromPredicate(({ target, type }) => Equal.equals(type, DependencyType.implicit) && compilers.has(nodes[target]?.data.root ?? '')),
            );
        });
        const compilerCycles = Array.dedupeWith(
            Record.collect(edgesByOrigin, (sourceProject, [edges]) =>
                edges.map(({ target }) => ({
                    sourceProject,
                    path: Option.all([Record.get(nodes, sourceProject), Record.get(nodes, target)]).pipe(
                        Option.map(([source, compiler]) => checkCircularPath(context.projectGraph, source, compiler).map(Struct.get('name'))),
                        Option.getOrElse(Array.empty<string>),
                    ),
                })),
            )
                .flat()
                .filter(({ path }) => path.length > 0),
            (left, right) => new Set(left.path).symmetricDifference(new Set(right.path)).size === 0,
        ).map(({ sourceProject, path }) => ({ sourceProject, message: `Circular dependency detected: ${path.join(' <-> ')}` }));
        const appViolations = Record.collect(dependencies, (sourceProject, edges) =>
            classified[sourceProject]?.allowApps === false
                ? edges
                      .filter(({ type, target }) => !Equal.equals(type, DependencyType.implicit) && nodes[target]?.type === 'app')
                      .flatMap(({ target }) => {
                          const files = (context.fileMapCache.fileMap.projectFileMap[sourceProject] ?? []).filter(({ deps }) => deps?.some((dep) => fileDataDepTarget(dep) === target));
                          return Array.match(files, { onEmpty: () => [{}], onNonEmpty: Array.map(Struct.pick(['file'])) }).map((evidence) => ({ sourceProject, ...evidence, message: `A dependency on an app project is forbidden (found "${target}")` }));
                      })
                : [],
        ).flat();
        return ENFORCE_BOUNDARIES.implementation({ ...context, projectGraph: { ...context.projectGraph, nodes: Record.map(classified, ({ node }) => (node.type === 'app' ? { ...node, type: 'lib' } : node)), dependencies: Record.map(edgesByOrigin, ([, edges]) => edges) }, ruleOptions: { depConstraints } }).then(
            ({ details }) => ({ severity: 'high', details: { ...details, violations: [...appViolations, ...compilerCycles, ...details.violations] } }),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
