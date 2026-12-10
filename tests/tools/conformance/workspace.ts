import type { ConformanceRule } from '@nx/conformance';
import { conformanceRulesRunner } from '@nx/conformance/rules-runner';
import { convertToReadOnly, convertToWritable, createReadOnlyTree, createStubbedProjectGraphAndFileMapCache, type ProjectNodesWithFiles } from '@nx/conformance/testing';
import type { ProjectConfiguration, ProjectGraphExternalNode, ProjectGraphProjectNode } from '@nx/devkit';
import { flushChanges, resetWorkspaceContext } from '@nx/devkit/internal';
import { Effect, Formatter, Predicate, Record, Struct, UndefinedOr } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const reported =
    <Options>(rule: ConformanceRule<Options>, ruleOptions: Options) =>
    ({
        projects,
        files = {},
        externalNodes = {},
        setup,
    }: {
        readonly projects: Record.ReadonlyRecord<
            string,
            Omit<ProjectConfiguration, 'root'> & {
                readonly root?: string;
                readonly type?: ProjectGraphProjectNode['type'];
                readonly projectFiles?: readonly string[];
                readonly depsItCreates?: NonNullable<ProjectNodesWithFiles['projectFiles']>[number]['depsItCreates'];
            }
        >;
        readonly files?: Record.ReadonlyRecord<string, unknown>;
        readonly externalNodes?: Record.ReadonlyRecord<string, ProjectGraphExternalNode>;
        readonly setup?: (root: string) => void;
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
            const { projectGraph, fileMapCache } = yield* Effect.promise(() =>
                createStubbedProjectGraphAndFileMapCache(
                    writable,
                    Record.collect(projects, (name, { type = 'lib', projectFiles = ['project.json'], depsItCreates = [], ...data }): ProjectNodesWithFiles => ({
                        projectNode: { name, type, data: { root: `libs/${name}`, ...data } },
                        projectFiles: projectFiles.map((file, at) => ({ projectRootRelativeFile: file, depsItCreates: at === 0 ? depsItCreates : [] })),
                    })),
                ),
            );
            Record.toEntries(files).forEach(([file, content]) => {
                writable.write(file, Predicate.isString(content) ? content : Formatter.formatJson(content));
            });
            flushChanges(writable.root, writable.listChanges());
            UndefinedOr.map(setup, (run) => run(writable.root));
            const { ruleResults } = yield* Effect.promise(() =>
                conformanceRulesRunner({
                    tree: convertToReadOnly(writable),
                    projectGraph: { ...projectGraph, externalNodes },
                    fileMapCache,
                    loadedRules: [
                        {
                            ruleSpecifier: rule.name,
                            ruleModule: { ...Struct.pick(rule, ['name', 'category', 'description']), implementation: (context) => rule.implementation({ ...context, ruleOptions }) },
                        },
                    ],
                    applyFixGenerators: false,
                }),
            );
            const [result] = ruleResults;
            const checked = yield* Effect.fromNullishOr(result).pipe(
                Effect.filterOrFail(
                    ({ severity }) => severity === 'high',
                    (held) => `Expected rule "${rule.name}" to report high severity, received ${held.severity}`,
                ),
                Effect.orDie,
            );
            return checked.details.violations.map(({ sourceProject, file, workspaceViolation, message }) => ({
                ...(sourceProject !== undefined && { sourceProject }),
                ...(file !== undefined && { file }),
                ...(workspaceViolation !== undefined && { workspaceViolation }),
                message,
            }));
        }).pipe(Effect.scoped, Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export { reported };
