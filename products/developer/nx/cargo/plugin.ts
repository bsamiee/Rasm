import { dirname, join, posix, relative, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { AggregateCreateNodesError, type CreateNodes, type CreateNodesContext, DependencyType, hashArray, normalizePath, type ProjectConfiguration, type RawProjectGraphDependency } from '@nx/devkit';
import { getNamedInputs, globWithWorkspaceContext, mergeTargetConfigurations } from '@nx/devkit/internal';
import { type Anchor, anchored, caching, inferring, inside, linking, manifested } from '@rasm/nx/inference';
import { run } from '@rasm/nx/runtime';
import { Array, Config, Effect, FileSystem, Function, flow, identity, Option, Record, Schema, String, Struct } from 'effect';
import { crateInputs, projectTargets, released } from '#/targets';
import { CLIPPY, CONFIG, DENY, MANIFEST, type Member, NEXTEST, placed, type Reading, resolved, type Workspace, workspaces } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONFIGURED = [...CONFIG, ...CLIPPY, NEXTEST, ...Object.values(DENY).flat()].map((file) => `**/${file}`);
const LAYOUT = ['src/{main,lib}.rs', '{src/bin,examples,tests,benches}/{*.rs,*/main.rs}', 'build.rs', '{README,README.md,README.txt}'] as const;
const PANICKING = /\bpanic\s*=\s*"/u;
const VARIABLES = ['CARGO_TARGET_DIR', 'CARGO_BUILD_TARGET_DIR', 'CARGO_BUILD_TARGET', 'CARGO_RESOLVER_FEATURE_UNIFICATION', 'CARGO_RESOLVER_LOCKFILE_PATH', 'CARGO_UNSTABLE_FEATURE_UNIFICATION', 'CLIPPY_CONF_DIR'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const inferred = Effect.fnUntraced(function* (context: CreateNodesContext, anchor: Anchor, workspace: Workspace) {
    const roots = [...new Map<string, Option.Option<Member>>([[workspace.root, Option.none()], ...workspace.members.map((member) => [member.root, Option.some(member)] as const)])];
    const manifests = yield* Effect.forEach(roots, ([root]) => Effect.transposeOption(Option.liftPredicate(manifested(context.workspaceRoot, root), () => anchor.holds(root))));
    const present = Array.zip(roots, manifests).filter(([[, member], stated]) => Option.isSome(member) || Option.isSome(stated));
    const projects = Record.fromIterableWith(present, ([[root, member], manifest]): [string, ProjectConfiguration] => {
        const declared = Option.flatMapNullishOr(member, (held) => held.crate.metadata?.nx?.targets).pipe(Option.getOrElse(Record.empty));
        const stated = Record.union(declared, Option.getOrElse(manifest, Record.empty), (own, written) => mergeTargetConfigurations(written, own));
        const delivery = Option.map(member, (held) => released(held, workspace));
        const targets = Record.union(projectTargets(workspace, member, stated, anchor, Option.match(delivery, { onNone: () => ({}), onSome: Struct.get('targets') })), declared, (derived, own) => mergeTargetConfigurations(own, derived));
        const crate = Option.zipWith(member, delivery, (held, shipped) => {
            const { default: sources } = getNamedInputs(resolve(context.workspaceRoot, root), context);
            const { implicitDependencies: implicit, tags = [] } = held.crate.metadata?.nx ?? {};
            return {
                name: String.kebabToSnake(held.crate.name),
                namedInputs: crateInputs(workspace, held, sources),
                ...(implicit !== undefined && { implicitDependencies: [...implicit] }),
                ...shipped,
                tags: ['technology:rust', ...(shipped.tags ?? []), ...tags],
                targets,
            };
        });
        return [root, { root, metadata: { technologies: ['rust'] }, targets, ...Option.getOrUndefined(crate) }];
    });
    return [posix.join(workspace.root, MANIFEST), { projects }] as const;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { link, createDependencies } = linking();

const createNodes: CreateNodes = [
    `**/${MANIFEST}`,
    inferring(Schema.Struct({}), run, function* (manifests, _, context) {
        const { workspaceRoot } = context;
        const anchor = anchored(workspaceRoot);
        const { stored, loaded } = placed(workspaceRoot);
        const [configured, stated] = yield* Effect.all([Effect.promise(() => globWithWorkspaceContext(workspaceRoot, CONFIGURED)), Effect.forEach(VARIABLES, (name) => Config.String(name).pipe(Config.withDefault('')))], { concurrency: 'unbounded' });
        const files = new Set([...manifests, ...configured]);
        const pass = yield* caching<{ readonly sources: readonly string[]; readonly readings: readonly Reading[]; readonly failures: readonly [string, Error][] }>({
            name: 'cargo.hash',
            modules: [import.meta.resolve('#/workspace')],
            extra: () =>
                Effect.map(
                    Effect.promise(() => globWithWorkspaceContext(workspaceRoot, Array.cartesianWith(manifests.map(posix.dirname), LAYOUT, posix.join))),
                    (laid) => [...laid, ...stated, platform, arch],
                ),
            keep: ({ failures }) => failures.length === 0,
        });
        const { readings, failures } = yield* pass.recall(
            hashArray([...manifests]),
            Effect.map(workspaces(workspaceRoot, manifests, files), (read) => {
                const [succeeded, failed] = Array.partition(read, identity);
                return { sources: [...manifests, ...CONFIGURED], readings: succeeded.map(stored), failures: failed };
            }),
        );
        const roots = Array.dedupe(readings.flatMap(({ metadata }) => metadata.packages.map(({ manifest_path }) => normalizePath(relative(workspaceRoot, dirname(manifest_path))) || '.'))).toSorted((left, right) => right.length - left.length);
        const sources = roots.map((root) => posix.join(root, '**/*.rs'));
        const scanning = yield* caching<{ readonly sources: readonly string[]; readonly panicking: readonly string[] }>({ name: 'cargo-cfg.hash', modules: [import.meta.url] });
        const { panicking } = yield* scanning.recall(
            hashArray(sources),
            Effect.gen(function* () {
                const fs = yield* FileSystem.FileSystem;
                const read = yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, sources));
                const texts = yield* Effect.forEach(read, (file) => fs.readFileString(join(workspaceRoot, file)), { concurrency: 'unbounded' });
                const tested = Array.zip(read, texts).filter(([, text]) => PANICKING.test(text));
                return { sources, panicking: Array.dedupe(Array.getSomes(tested.map(([file]) => Array.findFirst(roots, flow(inside, Function.apply(file)))))) };
            }),
        );
        const resolutions = readings.map((reading) => resolved(workspaceRoot, loaded(reading), files, new Set(panicking)));
        const members = resolutions.flatMap(({ root, members: crates }) => {
            const workspaceManifest = posix.join(root, MANIFEST);
            return crates.map((member) => ({ ...member, workspaceManifest }));
        });
        const located = new Map(members.map((member) => [dirname(member.crate.manifest_path), member] as const));
        const required = members.flatMap((member) => member.crate.dependencies.map((dependency) => ({ member, dependency })));
        yield* link(
            workspaceRoot,
            Function.constant(
                Array.getSomes(
                    required.map(({ member, dependency: { path, rename, name } }) =>
                        Option.fromUndefinedOr(path).pipe(
                            Option.flatMapNullishOr((at) => located.get(at)),
                            Option.map((linked): RawProjectGraphDependency => ({
                                source: member.root,
                                target: linked.root,
                                type: DependencyType.static,
                                sourceFile: member.inherited.includes(rename ?? name) ? member.workspaceManifest : member.manifest,
                            })),
                        ),
                    ),
                ),
            ),
        );
        const results = yield* Effect.forEach(resolutions, (workspace) => inferred(context, anchor, workspace));
        return yield* failures.length === 0 ? Effect.succeed(results) : Effect.fail(new AggregateCreateNodesError([...failures], results));
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
