import { posix } from 'node:path';
import { type CreateNodes, type CreateNodesContext, createNodesFromFiles, DependencyType, type RawProjectGraphDependency } from '@nx/devkit';
import { combineGlobPatterns, getNamedInputs, globWithWorkspaceContext } from '@nx/devkit/internal';
import { type Anchor, anchored, inferring, linking, manifested } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Function, Record, Schema } from 'effect';
import plugin from '#/package.json' with { type: 'json' };
import { memberInputs, memberTargets } from '#/targets';
import { MANIFEST, PRESETS, REGISTRY, resolved, type Tree } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LISTED = new Intl.ListFormat('en', { type: 'conjunction' });

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({ outputPath: Schema.optionalKey(Schema.String) }).annotate({
        description: 'outputPath: workspace folder each member writes its CPack archives under as <outputPath>/cpack, {projectName} naming the member, absent writes archives under packages in the member build folder',
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferred = Effect.fnUntraced(function* (context: CreateNodesContext, anchor: Anchor, settings: Options, matched: ReadonlySet<string>, linked: Tree['members'], file: string) {
    const tree = yield* resolved(context.workspaceRoot, file, matched);
    linked.push(...tree.members);
    const projects = yield* Effect.forEach(
        tree.members.filter((member) => Array.isReadonlyArrayNonEmpty(tree.workflows) && (member.compiled || member.registries.length > 0)),
        Effect.fnUntraced(function* (member: Tree['members'][number]) {
            const workflows = yield* Array.match(
                tree.workflows.filter(({ disabled }) => disabled.isDisjointFrom(member.requires)),
                {
                    onEmpty: () => new Cause.UnknownError(member.requires, `${file} lists no workflow preset whose configure preset leaves ${LISTED.format(member.requires)} enabled, which ${member.name} requires`),
                    onNonEmpty: Effect.succeed,
                },
            );
            const head = Array.headNonEmpty(workflows);
            const declared = yield* manifested(context.workspaceRoot, member.root);
            const targets = memberTargets(tree, member, settings, workflows, declared, anchor);
            const released = 'pack--cpack' in targets;
            const tags = [...(released ? ['release'] : []), ...head.confined.map((platform) => `os:${platform}`)];
            return {
                root: member.root,
                name: member.name,
                metadata: { technologies: ['cmake'] },
                ...(member.compiled && { namedInputs: { default: memberInputs(tree, member, head, getNamedInputs(member.root, context)['default']) } }),
                ...(Array.isReadonlyArrayNonEmpty(tags) && { tags }),
                ...(released && { release: { version: { versionActions: `${plugin.name}/release/version-actions` } } }),
                targets,
            };
        }),
    );
    return { projects: Record.fromIterableBy(projects, ({ root }) => root) };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { link, createDependencies } = linking();

const createNodes: CreateNodes = [
    `**/${PRESETS}`,
    inferring(Options, run, function* (matched, settings, context) {
        const listed = new Set(yield* Effect.promise(() => globWithWorkspaceContext(context.workspaceRoot, [combineGlobPatterns([PRESETS, MANIFEST, '*.cmake', REGISTRY.manifest, REGISTRY.configuration].map((file) => `**/${file}`))])));
        const presets = matched.filter((file) => listed.has(posix.join(posix.dirname(file), MANIFEST)));
        const linked: Tree['members'] = [];
        const anchor = anchored(context.workspaceRoot);
        const results = yield* Effect.promise(() => createNodesFromFiles((file) => run(inferred(context, anchor, settings, listed, linked, file)), presets, settings, context));
        yield* link(context.workspaceRoot, Function.constant(linked.flatMap(({ root, links }) => links.map((held): RawProjectGraphDependency => ({ source: root, target: held.root, type: DependencyType.static, sourceFile: held.file })))));
        return results;
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
