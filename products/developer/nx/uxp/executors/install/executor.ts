import { cp } from 'node:fs/promises';
import { dirname, join, posix } from 'node:path';
import { platform } from 'node:process';
import { createProjectFileMapUsingProjectGraph, normalizePath, type ProjectGraph, type ProjectGraphProjectNode } from '@nx/devkit';
import { executor } from '@rasm/nx/executor';
import { install } from '@rasm/nx/install';
import { paths } from '@rasm/nx/paths';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Cause, Console, Effect, FileSystem, Option, Path, Result, Schema, SemVer } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';
import { Uxp } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLUGINS_INFO_DISABLED = new Set(['AI']);
const LOCAL_PLUGINS = '$localPlugins';
const UNLISTED = '{"plugins":[]}';

// --- [MODELS] --------------------------------------------------------------------------

const PluginsInfo = Schema.fromJsonString(
    Schema.Struct({
        plugins: Schema.Array(
            Schema.StructWithRest(
                Schema.Struct({
                    pluginId: Schema.NonEmptyString,
                    path: Schema.optionalKey(Schema.String),
                    status: Schema.optionalKey(Schema.Literals(['enabled', 'disabled'])),
                    hostMinVersion: Schema.optionalKey(Schema.String),
                }),
                [Schema.Record(Schema.String, Schema.Unknown)],
            ),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const addonRelative = (other: string): string | undefined => {
    const segments = other.split('/');
    const index = segments.findIndex((segment) => segment.endsWith('.uxpaddon'));
    return index === -1 ? undefined : segments.slice(index).join('/');
};

const collectPackageEntries = (root: string, folder: string, sources: readonly string[]): readonly (readonly [string, string])[] =>
    Array.filterMap(sources, (other) => {
        const rel = posix.relative(folder, other);
        const target = paths.isContained(rel) ? rel : addonRelative(other);
        return target === undefined ? Result.failVoid : Result.succeed([target, join(root, other)] as const);
    });

const resolveUnpackedPackages = Effect.fnUntraced(function* (root: string, project: ProjectGraphProjectNode, projectGraph: ProjectGraph, targetName: string, written: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const rawSources =
        written.length > 0
            ? written
            : (
                  (yield* Effect.tryPromise({
                      try: () => createProjectFileMapUsingProjectGraph(projectGraph),
                      catch: (cause) => new Cause.UnknownError(cause, 'Failed to build project file map'),
                  }))[project.name] ?? []
              ).map(({ file }) => file);
    const sources = rawSources.map(normalizePath);
    const candidates = sources.filter((file) => !file.endsWith(Uxp.ARCHIVE_EXT) && posix.basename(file) === Uxp.MANIFEST_FILE);
    const found = yield* Effect.filterMapEffect(
        candidates,
        (file) =>
            fs.readFileString(join(root, file)).pipe(
                Effect.flatMap(Schema.decodeEffect(Uxp.ManifestJson)),
                Effect.map((manifest) => {
                    const folder = posix.dirname(file);
                    return Result.succeed({ manifest, at: join(root, folder), entries: collectPackageEntries(root, folder, sources) });
                }),
                Effect.orElseSucceed(() => Result.failVoid),
            ),
        { concurrency: 'unbounded' },
    );
    return yield* Array.match(found, {
        onEmpty: () => Effect.fail(new Cause.NoSuchElementError(`${project.name}:${targetName} finds no ${Uxp.MANIFEST_FILE} it takes in what ${written.length > 0 ? 'its builds wrote' : 'its folder holds'}`)),
        onNonEmpty: Effect.succeed,
    });
});

const planInstall = Effect.fnUntraced(function* (manifest: Uxp['Manifest']) {
    const [fs, path, root] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Uxp.adobeFolder]);
    const { id, name } = manifest;
    const version = SemVer.format(manifest.version);
    const externalFolder = path.join(root, 'UXP', 'Plugins', 'External');
    const folderName = `${id}_${version}`;
    const target = path.join(externalFolder, folderName);
    const folders = yield* fs.readDirectory(externalFolder).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const registryHosts = Array.dedupeWith(
        Uxp.hostsOf(manifest).filter(({ app }) => !PLUGINS_INFO_DISABLED.has(app)),
        (left, right) => left.app === right.app,
    );
    const registryPlans = yield* Effect.forEach(
        registryHosts,
        Effect.fnUntraced(function* ({ app, minVersion }) {
            const registryFile = path.join(root, 'UXP', 'PluginsInfo', 'v1', `${app}.json`);
            const text = yield* Effect.catchReason(fs.readFileString(registryFile), 'PlatformError', 'NotFound', () => Effect.succeed(UNLISTED));
            const { plugins } = yield* Schema.decodeEffect(PluginsInfo)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `Failed to decode plugins array of ${registryFile}`)));
            const existing = Array.findFirstWithIndex(plugins, ({ pluginId }) => pluginId === id);
            const [previous, index] = Option.getOrElse(existing, () => [undefined, plugins.length] as const);
            const row = {
                ...previous,
                hostMinVersion: SemVer.format(minVersion),
                name,
                path: `${LOCAL_PLUGINS}/External/${folderName}`,
                pluginId: id,
                status: 'enabled',
                type: 'uxp',
                versionString: version,
            };
            const priorPath = Option.flatMapNullishOr(existing, ([entry]) => entry.path?.replace(LOCAL_PLUGINS, path.dirname(externalFolder).replaceAll('$', '$$$$'))).pipe(Option.map(path.normalize));
            const formatting = text === UNLISTED ? {} : { formattingOptions: versionActions.detectJsonFormatting(text) };
            return {
                file: registryFile,
                text: applyEdits(text, modify(text, ['plugins', index], row, formatting)),
                priorPath,
            };
        }),
        { concurrency: 'unbounded' },
    );
    const earlier = [...folders.filter((each) => each.startsWith(`${id}_`)).map((each) => path.join(externalFolder, each)), ...registryPlans.flatMap(({ priorPath }) => Option.toArray(priorPath)), path.join(root, 'CEP', 'extensions', id)];
    return {
        target,
        registries: registryPlans.map(({ file, text }) => ({ file, text })),
        earlier: Array.dedupe(earlier).filter((entryPath) => path.relative(entryPath, target) !== ''),
    };
});

const installPackage = Effect.fnUntraced(function* ({ manifest, at, entries }: { readonly manifest: Uxp['Manifest']; readonly at: string; readonly entries: readonly (readonly [string, string])[] }) {
    yield* Uxp.PLATFORMS.some((allowed) => allowed === platform) ? Effect.void : Effect.fail(new Cause.UnknownError(Uxp.PLATFORMS, `${at}: uxp installs on ${Uxp.PLATFORMS.join(', ')}, not ${platform}`));
    const fs = yield* FileSystem.FileSystem;
    const [{ target, registries, earlier }, stagedPlugin] = yield* Effect.all([planInstall(manifest), fs.makeTempDirectoryScoped()]);
    yield* Effect.forEach(
        entries,
        ([rel, source]) =>
            Effect.tryPromise({
                try: () => cp(source, join(stagedPlugin, rel), { dereference: true, recursive: true }),
                catch: (cause) => new Cause.UnknownError(cause, `Failed to copy ${source} to ${join(stagedPlugin, rel)}`),
            }),
        { concurrency: 'unbounded', discard: true },
    );
    const stagedRegistries = yield* Effect.forEach(
        registries,
        Effect.fnUntraced(function* ({ file, text }) {
            const temp = yield* fs.makeTempFileScoped();
            yield* fs.writeFileString(temp, text);
            return [temp, file] as const;
        }),
        { concurrency: 'unbounded' },
    );
    yield* install([[stagedPlugin, target], ...stagedRegistries]);
    yield* Effect.forEach(earlier, (stale) => fs.remove(stale, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true });
    yield* Console.log(`installed: ${at} -> ${target} (${dirname(target)})`);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const installUxp = executor(
    Schema.Struct({}).annotate({
        description: 'Installs an unpacked Adobe UXP plugin build into the per-user UXP folder and PluginsInfo registry, replacing earlier folders and CEP extensions',
    }),
    function* (_options, { files, project, projectGraph, root, targetName = 'install' }) {
        const packages = yield* resolveUnpackedPackages(root, project, projectGraph, targetName, yield* files);
        yield* Effect.forEach(packages, (pkg) => Effect.scoped(installPackage(pkg)), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installUxp };
