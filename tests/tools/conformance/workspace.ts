import type { ConformanceRule } from '@nx/conformance';
import { convertToReadOnly, convertToWritable, createReadOnlyTree, createStubbedProjectGraphAndFileMapCache, type ProjectNodesWithFiles } from '@nx/conformance/testing';
import type { ProjectConfiguration, ProjectGraphExternalNode } from '@nx/devkit';
import { flushChanges, resetWorkspaceContext } from '@nx/devkit/internal';
import { Effect, Formatter, Predicate, Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const reported =
    <Options>(rule: ConformanceRule<Options>, ruleOptions: Options) =>
    ({
        projects,
        files = {},
        externalNodes = {},
    }: {
        readonly projects: Record.ReadonlyRecord<string, Omit<ProjectConfiguration, 'root'> & { readonly root?: string; readonly projectFiles?: readonly string[]; readonly depsItCreates?: NonNullable<ProjectNodesWithFiles['projectFiles']>[number]['depsItCreates'] }>;
        readonly files?: Record.ReadonlyRecord<string, unknown>;
        readonly externalNodes?: Record.ReadonlyRecord<string, ProjectGraphExternalNode>;
    }) =>
        Effect.gen(function* () {
            const { tree } = yield* Effect.acquireRelease(
                Effect.promise(() => createReadOnlyTree()),
                ({ cleanup }) =>
                    Effect.sync(() => {
                        resetWorkspaceContext();
                        cleanup();
                    }),
            );
            const writable = convertToWritable(tree);
            Record.toEntries(files).forEach(([file, content]) => {
                writable.write(file, Predicate.isString(content) ? content : Formatter.formatJson(content));
            });
            const { projectGraph, fileMapCache } = yield* Effect.promise(() =>
                createStubbedProjectGraphAndFileMapCache(
                    writable,
                    Record.collect(projects, (name, { projectFiles = ['project.json'], depsItCreates = [], ...data }): ProjectNodesWithFiles => ({
                        projectNode: { name, type: 'lib', data: { root: `libs/${name}`, ...data } },
                        projectFiles: projectFiles.map((file, at) => ({ projectRootRelativeFile: file, depsItCreates: at === 0 ? depsItCreates : [] })),
                    })),
                ),
            );
            flushChanges(writable.root, writable.listChanges());
            const { details } = yield* Effect.promise(() => rule.implementation({ tree: convertToReadOnly(writable), projectGraph: { ...projectGraph, externalNodes }, fileMapCache, ruleOptions }));
            return details.violations.map(({ sourceProject, file, message }) => ({
                ...(sourceProject !== undefined && { sourceProject }),
                ...(file !== undefined && { file }),
                message,
            }));
        }).pipe(Effect.scoped, Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export { reported };
