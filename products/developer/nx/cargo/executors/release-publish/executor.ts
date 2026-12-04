import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { executor, spawn } from '@rasm/nx/runtime';
import { Config, Console, Option, Record, Schema, SemVer, String, Struct } from 'effect';
import { readReleases } from '#/registry';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Previews a project without a tag or credential too, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        cwd: Schema.String.annotate({ description: 'Cargo workspace root, relative to the Nx workspace root' }),
        package: Schema.String.annotate({ description: 'Crate to publish' }),
        packages: Schema.Record(Schema.String, Schema.String).annotate({ description: 'Folder of each workspace crate it depends on by name, relative to the Nx workspace root, published beside it in a dry run' }),
        registry: Schema.optionalKey(Schema.String).annotate({ description: 'Registry of the token variable and version index, crates.io without it' }),
    }).annotate({
        hidden: true,
        description: 'Publishes a crate with cargo publish, and skips one without CARGO_REGISTRY_TOKEN, or CARGO_REGISTRIES_<NAME>_TOKEN for a named registry, without a tag of it at HEAD, or with the tagged version in the registry',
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
            : Console.log(`skipped ${named}: ${Option.match(published, { onNone: () => `${credential} not set`, onSome: (version) => `registry holds ${version}` })}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
