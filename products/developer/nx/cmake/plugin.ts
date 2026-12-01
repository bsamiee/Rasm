import { posix } from 'node:path';
import { AggregateCreateNodesError, type CreateNodes, type CreateNodesContext, DependencyType, type RawProjectGraphDependency } from '@nx/devkit';
import { combineGlobPatterns, globWithWorkspaceContext } from '@nx/devkit/internal';
import { type Anchor, anchored, inferring, linking, manifested } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Function, Record, Schema } from 'effect';
import { memberProject } from '#/targets';
import { MANIFEST, PRESETS, REGISTRY, readTree, type Tree } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LISTED = new Intl.ListFormat('en', { type: 'conjunction' });

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }).annotate({
        description: 'outputPath: workspace folder each member writes its CPack archives under as <outputPath>/cpack, {projectName} naming the member, absent writes archives under packages in the member build folder',
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferred = Effect.fnUntraced(function* (context: CreateNodesContext, anchor: Anchor, settings: Options, listed: ReadonlySet<string>, file: string) {
    const tree = yield* readTree(context.workspaceRoot, file, listed);
    const projects = yield* Effect.forEach(
        Array.isReadonlyArrayNonEmpty(tree.workflows) ? tree.members.filter((member) => member.compiled || member.registries.length > 0) : [],
        Effect.fnUntraced(function* (member: Tree['members'][number]) {
            const workflows = yield* Array.match(
                tree.workflows.filter(({ disabled }) => disabled.isDisjointFrom(member.requires)),
                {
                    onEmpty: () => new Cause.UnknownError(member.requires, `${file} lists no workflow preset whose configure preset leaves ${LISTED.format(member.requires)} enabled, which ${member.name} requires`),
                    onNonEmpty: Effect.succeed,
                },
            );
            const declared = yield* manifested(context.workspaceRoot, member.root);
            return { root: member.root, name: member.name, metadata: { technologies: ['cmake'] }, ...memberProject(tree, member, settings, workflows, declared, context, anchor) };
        }),
        { concurrency: 'unbounded' },
    );
    return {
        file,
        projects: Record.fromIterableBy(projects, ({ root }) => root),
        links: tree.members.flatMap(({ root, links }) => links.map((held): RawProjectGraphDependency => ({ source: root, target: held.root, type: DependencyType.static, sourceFile: held.file }))),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { link, createDependencies } = linking();

const createNodes: CreateNodes = [
    `**/${PRESETS}`,
    inferring(Options, run, function* (matched, settings, context) {
        const listed = new Set(yield* Effect.promise(() => globWithWorkspaceContext(context.workspaceRoot, [combineGlobPatterns([PRESETS, MANIFEST, '*.cmake', REGISTRY.manifest, REGISTRY.configuration].map((file) => `**/${file}`))])));
        const anchor = anchored(context.workspaceRoot);
        const [trees, failures] = yield* Effect.partition(
            matched.filter((file) => listed.has(posix.join(posix.dirname(file), MANIFEST))),
            (file) => Effect.mapError(inferred(context, anchor, settings, listed, file), (error): [string, Error] => [file, error]),
            { concurrency: 'unbounded' },
        );
        const results = trees.map(({ file, projects }) => [file, { projects }] as const);
        yield* link(context.workspaceRoot, Function.constant(trees.flatMap(({ links }) => links)));
        return yield* Array.match(failures, { onEmpty: () => Effect.succeed(results), onNonEmpty: (errors) => Effect.fail(new AggregateCreateNodesError(errors, results)) });
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
