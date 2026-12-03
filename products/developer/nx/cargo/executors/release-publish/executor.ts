import { pathToFileURL } from 'node:url';
import { credentialed, Dry, released } from '@rasm/nx/release';
import { dried, executor, spawned, Words } from '@rasm/nx/runtime';
import { Array, Effect, Equal, Option, Path, Schema, SemVer, Struct } from 'effect';
import { CRATES_IO, indexed } from '#/registry';
import { Crate, variable } from '#/workspace';

// --- [MODELS] --------------------------------------------------------------------------

const Publish = Dry.mapFields(
    Struct.assign({
        cwd: Schema.String.annotate({ description: 'Cargo workspace root, relative to the Nx workspace root' }),
        package: Schema.String.annotate({ description: 'Crate to publish' }),
        packages: Crate.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Workspace crates the crate reaches through path dependencies, published beside it under a dry run' }),
        registry: Schema.optionalKey(Schema.String).annotate({ description: 'Registry the crate names alone in its publish list, which cargo publish infers; it selects the sparse index this executor reads and the token variable it requires' }),
        __unparsed__: Words,
    }),
).annotate({
    title: 'Release publish',
    hidden: true,
    description:
        "Publishes a crate with cargo publish at the version of the project's tag at the checked-out commit, the tag nx release made from release.releaseTag.pattern, where the registry token variable Cargo reads (CARGO_REGISTRY_TOKEN, or CARGO_REGISTRIES_<NAME>_TOKEN for a named registry) is set and the sparse index of the registry lists no such version; names the variable where it is unset, publishes nothing where nx release released no version of the project at that commit or the registry holds it, and under a dry run runs cargo publish --dry-run over the crate and its workspace dependencies whatever the tags; runs through nx release publish",
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Publish, function* ({ dryRun, cwd: root, package: named, packages = [], registry, __unparsed__: words = [] }, context) {
    const [path, dry, node] = yield* Effect.all([Path.Path, dried(dryRun), Effect.flatMap(Effect.fromNullishOr(context.projectName), (project) => Effect.fromNullishOr(context.projectGraph.nodes[project]))]);
    const cwd = path.resolve(context.root, root);
    const members = [{ root: node.data.root, name: named }, ...(dry ? packages : [])];
    const selected = members.flatMap((member) => ['--package', `path+${pathToFileURL(path.resolve(context.root, member.root)).href}#${member.name}`]);
    const publish = ['cargo', 'publish', ...selected, ...(dry ? ['--dry-run'] : []), '--locked', ...words] as const;
    const credential = registry === undefined || registry === CRATES_IO.name ? 'CARGO_REGISTRY_TOKEN' : `CARGO_REGISTRIES_${variable(registry)}_TOKEN`;
    const [tagged, token] = yield* Effect.all([dry ? Effect.succeedNone : released(context), credentialed(credential)]);
    const published = yield* Option.match(
        Option.filter(tagged, () => Option.isSome(token)),
        { onNone: () => Effect.succeedNone, onSome: ({ extractedVersion }) => indexed(named, { registry, cwd }).pipe(Effect.map(Array.map(({ version }) => SemVer.format(version))), Effect.map(Array.findFirst(Equal.equals(extractedVersion)))) },
    );
    const delivered = spawned(publish, { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
    const skipped = Effect.annotateLogs(Effect.logWarning('skipped'), { package: named, unset: Option.isNone(token) ? [credential] : [], published: Option.getOrUndefined(published) });
    yield* dry ? delivered : Option.match(tagged, { onNone: () => Effect.void, onSome: () => (Option.isSome(token) && Option.isNone(published) ? delivered : skipped) });
    return { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Publish };
