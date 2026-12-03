import type { ConformanceRule, ConformanceRuleContext, ConformanceViolation, WritableConformanceTree } from '@nx/conformance';
import { createReadOnlyTree, createStubbedProjectGraphAndFileMapCache, type ProjectNodesWithFiles } from '@nx/conformance/testing';
import { joinPathFragments, type ProjectConfiguration, type ProjectGraphExternalNode } from '@nx/devkit';
import { flushChanges, resetWorkspaceContext } from '@nx/devkit/internal';
import { Array, Effect, Order, Record } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Workspace {
    readonly projects?: readonly ProjectNodesWithFiles[];
    readonly nxJson?: Readonly<Record<string, unknown>>;
    readonly files?: Readonly<Record<string, string>>;
    readonly externalNodes?: Readonly<Record<string, ProjectGraphExternalNode>>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const project = (name: string, data: Omit<ProjectConfiguration, 'root'> & { readonly root?: string } = {}, files: readonly string[] = [], depends: NonNullable<ProjectNodesWithFiles['projectFiles']>[number]['depsItCreates'] = []): ProjectNodesWithFiles => ({
    projectNode: { name, type: 'lib', data: { root: `libs/${name}`, ...data } },
    projectFiles: files.map((file, at) => ({ projectRootRelativeFile: file, depsItCreates: at === 0 ? [...depends] : [] })),
});

const withWorkspace = <A>({ projects = [], nxJson, files = {}, externalNodes = {} }: Workspace, use: (workspace: Omit<ConformanceRuleContext, 'ruleOptions'>) => Promise<A>) =>
    Effect.gen(function* () {
        const stated = [
            ...projects.flatMap(({ projectNode, projectFiles = [] }) => projectFiles.map(({ projectRootRelativeFile }) => [joinPathFragments(projectNode.data.root, projectRootRelativeFile), ''] as const)),
            ...Object.entries(files),
            ...Array.fromNullishOr(nxJson).map((settings) => ['nx.json', JSON.stringify(settings)] as const),
        ];
        const written = (writable: WritableConformanceTree): Promise<void> => {
            stated.forEach(([file, content]) => writable.write(file, content));
            flushChanges(writable.root, writable.listChanges());
            return Promise.resolve();
        };
        const { tree } = yield* Effect.acquireRelease(
            Effect.promise(() => createReadOnlyTree(written)),
            ({ cleanup }) =>
                Effect.sync(() => {
                    resetWorkspaceContext();
                    cleanup();
                }),
        );
        const { projectGraph, fileMapCache } = yield* Effect.promise(() => createStubbedProjectGraphAndFileMapCache(tree, [...projects]));
        return yield* Effect.promise(() => use({ tree, projectGraph: { ...projectGraph, dependencies: { ...Record.map(projectGraph.nodes, () => []), ...projectGraph.dependencies }, externalNodes: { ...projectGraph.externalNodes, ...externalNodes } }, fileMapCache }));
    }).pipe(Effect.scoped, Effect.runPromise);

const violations = <Options>(rule: ConformanceRule<Options>, ruleOptions: Options, fixture: Workspace = {}) => withWorkspace(fixture, (workspace) => rule.implementation({ ...workspace, ruleOptions }).then(({ details }) => details.violations));

const reported = (found: readonly ConformanceViolation[], rows: readonly string[]) =>
    Array.sort(
        found.map(({ sourceProject, file, message }) => `${sourceProject ?? file ?? 'workspace'} | ${message}`).map((text) => rows.find((row) => text.startsWith(row)) ?? text),
        Order.mapInput(Order.Number, (text: string) => (rows.includes(text) ? rows.indexOf(text) : rows.length)),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { project, reported, violations, withWorkspace };
