import { createRequire } from 'node:module';
import { posix } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import type boundaries from '@nx/conformance/enforce-project-boundaries';
import { DependencyType } from '@nx/devkit';
import { checkCircularPath, fileDataDepTarget } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Equal, Filter, Function, Option, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type DepConstraint = NonNullable<Parameters<typeof boundaries.default.implementation>[0]['ruleOptions']['depConstraints']>[number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const EPHEMERAL_TAG = /^(?:layer|scope):/u;
const UNCONSTRAINED_TAG = 'layer:';
const PUBLIC_PRIVATE_CONSTRAINT: DepConstraint = { sourceTag: 'npm:public', notDependOnProjectsWithTags: ['npm:private'] };
const isCompilerDependencies = Schema.is(Schema.Array(Schema.String));

// --- [MODELS] --------------------------------------------------------------------------

const DepConstraintFields = {
    onlyDependOnProjectsWithTags: Schema.Array(Schema.String).pipe(Schema.optionalKey),
    notDependOnProjectsWithTags: Schema.Array(Schema.String).pipe(Schema.optionalKey),
};
const DepConstraintSchema = Schema.Union([Schema.Struct({ sourceTag: Schema.String, ...DepConstraintFields }), Schema.Struct({ allSourceTags: Schema.Array(Schema.String), ...DepConstraintFields })]);
const sameDepConstraint = Schema.toEquivalence(DepConstraintSchema);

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
            readonly allowApps?: boolean;
        }
    >;
    readonly depConstraints?: readonly DepConstraint[];
}>({
    name: 'boundaries',
    category: 'consistency',
    description: 'Enforces folder-based layer, sub-layer deny, scoped project, visibility, compiler dependency existence, and workspace-wide circular dependency boundaries.',
    implementation: (context) => {
        const { nodes, dependencies } = context.projectGraph;
        const rows = Record.mapEntries(context.ruleOptions.layers, ({ dependsOn, notDependsOn = [], scoped = false, allowApps = false }, key) => {
            const folder = NxWorkspace.normalizeRoot(key);
            return [folder, { folder, dependsOn: dependsOn.map(NxWorkspace.normalizeRoot), notDependsOn: notDependsOn.map(NxWorkspace.normalizeRoot), scoped, allowApps }];
        });
        const folders = new Set([...Record.keys(rows), ...Record.values(rows).flatMap(({ dependsOn, notDependsOn }) => [...dependsOn, ...notDependsOn])]);
        const expandLayer = (target: string): readonly string[] =>
            folders
                .values()
                .filter((folder) => NxWorkspace.isContained(posix.relative(target, folder)))
                .map((folder) => `layer:${folder}`)
                .toArray();
        const projectRoots = new Set(Record.values(nodes).map(({ data }) => NxWorkspace.normalizeRoot(data.root)));
        const classified = Record.map(nodes, (node) => {
            const root = NxWorkspace.normalizeRoot(node.data.root);
            const chain = NxWorkspace.ancestorsOrSelf(root);
            const layer = Array.findFirst(chain, (at) => folders.has(at));
            const entry = layer.pipe(
                Option.flatMap((found) => Record.get(rows, found)),
                Option.map(({ folder, dependsOn, notDependsOn, scoped, allowApps }) => {
                    const sourceTag = scoped ? `scope:${chain.findLast((at) => projectRoots.has(at) && NxWorkspace.isContained(posix.relative(folder, at))) ?? root}` : `layer:${folder}`;
                    const denied = Array.dedupe(notDependsOn.flatMap(expandLayer));
                    return {
                        allowApps,
                        constraint: {
                            sourceTag,
                            onlyDependOnProjectsWithTags: Array.dedupe([...dependsOn.flatMap(expandLayer), ...(scoped ? [sourceTag] : [])]),
                            ...(denied.length > 0 && { notDependOnProjectsWithTags: denied }),
                        },
                    };
                }),
            );
            const constraint = Option.map(entry, Struct.get('constraint'));
            const preservedTags = (node.data.tags ?? []).filter((tag) => !EPHEMERAL_TAG.test(tag));
            const ephemeralTags = [...Option.toArray(layer).map((found) => `layer:${found}`), Option.match(constraint, { onNone: () => UNCONSTRAINED_TAG, onSome: Struct.get('sourceTag') })];
            const tags = Array.dedupe([...preservedTags, ...ephemeralTags]);
            return {
                node: { ...node, data: { ...node.data, tags } },
                constraint,
                allowApps: Option.match(entry, { onNone: Function.constTrue, onSome: Struct.get('allowApps') }),
            };
        });
        const uniqueLayerConstraints = Record.values(Record.fromIterableWith(Record.values(Record.getSomes(Record.map(classified, Struct.get('constraint')))), (constraint) => [constraint.sourceTag, constraint] as const));
        const depConstraints: DepConstraint[] = Array.dedupeWith([...uniqueLayerConstraints, { sourceTag: UNCONSTRAINED_TAG, onlyDependOnProjectsWithTags: ['*'] }, PUBLIC_PRIVATE_CONSTRAINT, ...(context.ruleOptions.depConstraints ?? [])], sameDepConstraint);
        const compilerRoots = Record.map(nodes, ({ data }) => {
            const raw: unknown = data.metadata?.['compilerDependencies'];
            return isCompilerDependencies(raw) ? raw.map(NxWorkspace.normalizeRoot) : [];
        });
        const missingCompilerDependencies = Record.collect(compilerRoots, (sourceProject, roots) =>
            Array.dedupe(roots)
                .filter((root) => !projectRoots.has(root))
                .map((root) => ({ sourceProject, message: `metadata.compilerDependencies names nonexistent project root "${root}"` })),
        ).flat();
        const dependenciesByRole = Record.map(dependencies, (edges, source) => {
            const roots = compilerRoots[source] ?? [];
            return Array.isReadonlyArrayNonEmpty(roots)
                ? Array.partition(
                      edges,
                      Filter.fromPredicate(({ target, type }) => {
                          const node = nodes[target];
                          return Equal.equals(type, DependencyType.implicit) && node !== undefined && node.type !== 'e2e' && roots.includes(NxWorkspace.normalizeRoot(node.data.root));
                      }),
                  )
                : ([[], edges] as const);
        });
        const compilerCycles = Record.collect(dependenciesByRole, (sourceProject, [edges]) =>
            edges.flatMap(({ target }) =>
                Option.all([Record.get(nodes, sourceProject), Record.get(nodes, target)]).pipe(
                    Option.map(([source, targetNode]) => checkCircularPath(context.projectGraph, source, targetNode)),
                    Option.filter((cycle) => cycle.length > 0),
                    Option.map((cycle) => ({ sourceProject, message: `Circular dependency detected: ${cycle.map(Struct.get('name')).join(' <-> ')}` })),
                    Option.toArray,
                ),
            ),
        ).flat();
        const appViolations = Record.collect(dependencies, (sourceProject, edges) =>
            Option.toArray(Record.get(classified, sourceProject))
                .filter(({ allowApps }) => !allowApps)
                .flatMap(() =>
                    edges
                        .filter(({ type, target }) => !Equal.equals(type, DependencyType.implicit) && nodes[target]?.type === 'app')
                        .flatMap(({ target }) => {
                            const files = (context.fileMapCache.fileMap.projectFileMap[sourceProject] ?? []).filter(({ deps }) => deps?.some((dep) => fileDataDepTarget(dep) === target)).map(Struct.get('file'));
                            return (files.length > 0 ? files : [undefined]).map((file) => ({ sourceProject, ...(file !== undefined && { file }), message: `A dependency on an app project is forbidden (found "${target}")` }));
                        }),
                ),
        ).flat();
        return ENFORCE_BOUNDARIES.implementation({
            ...context,
            projectGraph: {
                ...context.projectGraph,
                nodes: Record.map(classified, ({ node }) => (node.type === 'app' ? { ...node, type: 'lib' } : node)),
                dependencies: Record.map(dependenciesByRole, ([, edges]) => edges),
            },
            ruleOptions: { depConstraints },
        }).then(({ details }) => ({ severity: 'high', details: { ...details, violations: [...missingCompilerDependencies, ...appViolations, ...compilerCycles, ...details.violations] } }));
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
