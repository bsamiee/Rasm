import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { executor, spawn } from '@rasm/nx/runtime';
import { Config, Console, Option, Record, Schema, SemVer, String, Struct } from 'effect';
import { readReleases } from '#/registry';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints what the run publishes and publishes nothing, as NX_DRY_RUN=true does' }).pipe(Schema.optionalKey),
        cwd: Schema.String.annotate({ description: 'Cargo workspace root, relative to the Nx workspace root' }),
        package: Schema.String.annotate({ description: 'Crate to publish' }),
        packages: Schema.Record(Schema.String, Schema.String).annotate({ description: 'Folder of each workspace crate the crate reaches through path dependencies, relative to the Nx workspace root, by package name, published beside it under a dry run' }),
        registry: Schema.optionalKey(Schema.String).annotate({ description: 'Registry the crate names alone in its publish list, which cargo publish infers; it selects the sparse index this executor reads and the token variable it requires' }),
    }).annotate({
        title: 'Release publish',
        hidden: true,
        description:
            "Publishes a crate with cargo publish at the version of the project's tag at the checked-out commit, the tag nx release made from release.releaseTag.pattern, where the registry token variable Cargo reads (CARGO_REGISTRY_TOKEN, or CARGO_REGISTRIES_<NAME>_TOKEN for a named registry) is set and the sparse index of the registry lists no such version; names the variable where it is unset, publishes nothing where nx release released no version of the project at that commit or the registry holds it, and under a dry run runs cargo publish --dry-run over the crate and its workspace dependencies whatever the tags; runs through nx release publish",
    }),
    function* ({ dryRun, cwd: at, package: named, packages, registry, __unparsed__: words }, { project, root, tag }) {
        const released = yield* tag;
        const cwd = resolve(root, at);
        const credential = registry === undefined ? 'CARGO_REGISTRY_TOKEN' : `CARGO_REGISTRIES_${String.kebabToSnake(registry).toUpperCase()}_TOKEN`;
        const token = yield* Config.option(Config.String(credential));
        const versions = dryRun || Option.isNone(token) ? [] : yield* readReleases(named, { registry, cwd });
        const published = Option.filter(Option.map(released, Struct.get('extractedVersion')), (version) => versions.some((held) => SemVer.format(held.version) === version));
        const selected = Record.collect({ ...(dryRun && packages), [named]: project.data.root }, (name, folder) => `--package=${pathToFileURL(resolve(root, folder)).href}#${name}`);
        yield* dryRun || (Option.isSome(token) && Option.isNone(published))
            ? spawn(['cargo', 'publish', ...selected, ...(dryRun ? ['--dry-run'] : []), '--locked', ...words], { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' })
            : Console.log(`Skipped ${named}: ${Option.match(published, { onNone: () => `${credential} is not set`, onSome: (version) => `registry holds ${version}` })}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
