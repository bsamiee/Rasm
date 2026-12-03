import { pathToFileURL } from 'node:url';
import { deliver } from '@rasm/nx/deliver';
import { Dry, spawned, Words } from '@rasm/nx/runtime';
import { Config, Effect, Option, Path, Schema, SemVer, Struct } from 'effect';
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

const execute = deliver(Publish, function* ({ dryRun, cwd: at, package: named, packages = [], registry, __unparsed__: words }, { project, root, tag }) {
    const path = yield* Path.Path;
    const cwd = path.resolve(root, at);
    const selected = [{ root: project.data.root, name: named }, ...(dryRun ? packages : [])].flatMap((crate) => ['--package', `path+${pathToFileURL(path.resolve(root, crate.root)).href}#${crate.name}`]);
    const credential = registry === undefined || registry === CRATES_IO.name ? 'CARGO_REGISTRY_TOKEN' : `CARGO_REGISTRIES_${variable(registry)}_TOKEN`;
    const token = yield* Config.option(Config.String(credential));
    const versions = dryRun || Option.isNone(token) ? [] : yield* indexed(named, { registry, cwd });
    const published = Option.filter(Option.map(tag, Struct.get('extractedVersion')), (version) => versions.some((held) => SemVer.format(held.version) === version));
    yield* dryRun || (Option.isSome(token) && Option.isNone(published))
        ? spawned(['cargo', 'publish', ...selected, ...(dryRun ? ['--dry-run'] : []), '--locked', ...words], { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' })
        : Effect.annotateLogs(Effect.logWarning('skipped'), { package: named, unset: Option.isNone(token) && credential, published: Option.getOrUndefined(published) });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Publish };
