import { posix } from 'node:path';
import { AggregateCreateNodesError, type CreateNodes, type CreateNodesContext, DependencyType, type RawProjectGraphDependency } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { PRESETS } from '@rasm/nx/cmake-presets';
import { anchored, inferring, linking, LISTED, manifested } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Function, Record, Struct } from 'effect';
import { memberProject, Options } from '#/targets';
import { MANIFEST, REGISTRY, readTree } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferTree = (context: CreateNodesContext, settings: Options, listed: ReadonlySet<string>) => {
    const anchor = anchored(context.workspaceRoot);
    return Effect.fnUntraced(
        function* (file: string) {
            const tree = yield* readTree(context.workspaceRoot, file, listed);
            const projects = yield* Effect.forEach(
                Array.isReadonlyArrayNonEmpty(tree.workflows) ? tree.members.filter((member) => member.compiled || member.registries.length > 0) : [],
                (member) =>
                    Effect.zipWith(
                        Array.match(
                            tree.workflows.filter(({ disabled }) => disabled.isDisjointFrom(member.requires)),
                            {
                                onEmpty: () => new Cause.UnknownError(member.requires, `${file} lists no workflow preset whose configure preset leaves ${LISTED.format(member.requires)} enabled, which ${member.name} requires`),
                                onNonEmpty: Effect.succeed,
                            },
                        ),
                        manifested(context.workspaceRoot, member.root),
                        (workflows, declared) => memberProject(tree, member, settings, workflows, declared, context, anchor),
                    ),
                { concurrency: 'unbounded' },
            );
            return {
                file,
                projects: Record.fromIterableBy(projects, Struct.get('root')),
                links: tree.members.flatMap(({ root, links }) => links.map((held): RawProjectGraphDependency => ({ source: root, target: held.root, type: DependencyType.static, sourceFile: held.file }))),
            };
        },
        (effect, file) => Effect.mapError(effect, (error): [string, Error] => [file, error]),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { link, createDependencies } = linking();

const createNodes: CreateNodes = [
    `**/${PRESETS}`,
    inferring(Options, run, function* (matched, settings, context) {
        const listed = new Set(yield* Effect.promise(() => globWithWorkspaceContext(context.workspaceRoot, [`**/${PRESETS}`, `**/${MANIFEST}`, '**/*.cmake', `**/${REGISTRY.manifest}`, `**/${REGISTRY.configuration}`])));
        const [trees, failures] = yield* Effect.partition(
            matched.filter((file) => listed.has(posix.join(posix.dirname(file), MANIFEST))),
            inferTree(context, settings, listed),
            { concurrency: 'unbounded' },
        );
        const results = trees.map(({ file, projects }) => [file, { projects }] as const);
        yield* link(context.workspaceRoot, Function.constant(trees.flatMap(Struct.get('links'))));
        return yield* Array.match(failures, { onEmpty: () => Effect.succeed(results), onNonEmpty: (errors) => Effect.fail(new AggregateCreateNodesError(errors, results)) });
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
