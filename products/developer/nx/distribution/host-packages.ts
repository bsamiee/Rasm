import { constants, openAsBlob } from 'node:fs';
import { cp } from 'node:fs/promises';
import { basename, dirname, extname, join, posix } from 'node:path';
import { arch, platform } from 'node:process';
import { patch } from '@decimalturn/toml-patch';
import type { NodeServices } from '@effect/platform-node/NodeServices';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { install } from '@rasm/nx/install';
import { type executor, spawn } from '@rasm/nx/runtime';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/packaging';
import { Array, Cause, Config, Effect, FileSystem, Glob, Option, Order, pipe, Predicate, Record, Result, Schedule, Schema, type Scope, SemVer, Stream, Struct } from 'effect';
import { Toml, Yaml, Zip } from 'effect/encoding';
import { HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { parseDocument, Scalar } from 'yaml';

// --- [TYPES] ---------------------------------------------------------------------------

interface Manifest {
    readonly name: string;
    readonly version?: string;
    readonly platforms?: readonly string[];
    readonly foreign?: boolean;
    readonly folders?: readonly string[];
    readonly references?: typeof References.Type;
    readonly packages?: (typeof Plugin.Type)['nx']['packages'];
}

interface Package extends Manifest {
    readonly host: Host & { readonly archive: string };
    readonly version: string;
    readonly at: string;
    readonly packed: boolean;
    readonly text: string;
    readonly entries: readonly (readonly [name: string, at: string])[];
    readonly tags: readonly string[];
}

interface Operation {
    readonly command: string;
    readonly help?: string;
}

interface Host {
    readonly manifest: string;
    readonly technology: string;
    readonly archive?: string;
    readonly configurations?: Readonly<Record<string, object>>;
    readonly lock?: string;
    readonly runtime?: string;
    readonly read: (text: string, file: string) => Effect.Effect<Option.Option<Manifest>, Error>;
    readonly write?: (text: string, version: string, file: string) => Effect.Effect<string, Error>;
    readonly build?: Operation & { readonly executor: 'extension-build' | 'package'; readonly options?: (file: string) => object };
    readonly check?: Operation & { readonly argv: readonly string[] };
    readonly pack?: (found: Package, file: string, options: { readonly nativeSdks?: Readonly<Record<string, string>>; readonly __unparsed__: readonly string[] }) => Effect.Effect<void, Error, NodeServices | Scope.Scope>;
    readonly install?: Operation & { readonly platforms?: readonly string[]; readonly unpacked?: true; readonly run: (found: Package, words: readonly string[]) => Effect.Effect<void, Error, NodeServices | Scope.Scope> };
    readonly serve?: string;
    readonly publish?: Operation & {
        readonly store: string;
        readonly credential: string;
        readonly open: (
            found: Package,
            store: string,
            token: string,
            options: { readonly item?: string; readonly __unparsed__: readonly string[] },
        ) => Effect.Effect<{ readonly state: string; readonly push?: Effect.Effect<string, Error | HttpClientError.HttpClientError, NodeServices | HttpClient.HttpClient> }, Error | HttpClientError.HttpClientError, HttpClient.HttpClient>;
    };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PYTHON = ['run', '--no-project', 'python', '-c'] as const;
const BLENDER_EXT_PATH = "shutil.which('blender_ext.py', os.F_OK)";
const BUILDER = [...PYTHON, `import os, runpy, shutil, sys; sys.argv[0] = ${BLENDER_EXT_PATH}; runpy.run_path(sys.argv[0], run_name='__main__')`] as const;
const BLENDER: Partial<Record<NodeJS.Platform, string>> = { darwin: 'macos', linux: 'linux', win32: 'windows' };
const YAK: Readonly<Record<string, string>> = { darwin: 'mac', win32: 'win' };

// --- [MODELS] --------------------------------------------------------------------------

const Platforms = Schema.String.pipe(Schema.Array, Schema.optionalKey);
const Extension = Schema.Struct({ id: Schema.String, version: Schema.String, platforms: Platforms, build: Schema.optionalKey(Schema.Struct({ generated: Schema.optionalKey(Schema.Struct({ platforms: Platforms })) })) });
const Extensions = Schema.Struct({ data: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, platforms: Platforms })) });
const Yak = Schema.Struct({ name: Schema.String, version: Schema.String, authors: Schema.Array(Schema.String), description: Schema.String });
const Distributions = Schema.Struct({ distributions: Schema.Array(Schema.Struct({ filename: Schema.String })) });
const Stub = Schema.fromJsonString(Schema.Struct({ main_library: Schema.Struct({ install_names: Schema.Array(Schema.Struct({ name: Schema.String })) }) }));
const Chrome = Schema.fromJsonString(Schema.Struct({ manifest_version: Schema.Literal(3), version: Schema.String }));
const Answer = Schema.fromJsonString(Schema.Struct({ extensions: Schema.Struct({ id: Schema.String, path: Schema.String }).pipe(Schema.Array, Schema.optionalKey), extensionPages: Schema.Struct({ id: Schema.Int, url: Schema.String }).pipe(Schema.Array, Schema.optionalKey) }));
const Claude = Schema.fromJsonString(Schema.Struct({ name: Schema.String, version: Schema.String }));
const Revision = Schema.Struct({ state: Schema.String, distributionChannels: Schema.Array(Schema.Struct({ crxVersion: Schema.String })) }).pipe(Schema.optionalKey);
const Ended = Schema.Literals(['REJECTED', 'CANCELLED']);
const Flag = Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)));
const Status = Schema.Struct({ publishedItemRevisionStatus: Revision, submittedItemRevisionStatus: Revision, takenDown: Flag, warned: Flag, lastAsyncUploadState: Schema.optionalKey(Schema.String) });
const Upload = Schema.Struct({ uploadState: Schema.optionalKey(Schema.String) });
const Submitted = Schema.Struct({ state: Schema.String, warningInfo: Schema.Struct({ warnings: Schema.Array(Schema.Struct({ description: Schema.String })) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ warnings: [] }))) });
const References = Schema.Array(Schema.Struct({ name: Schema.String, enabled: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) }).pipe(Schema.encodeKeys({ name: 'Name', enabled: 'Enabled' }))).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Project = Schema.fromJsonString(Schema.Struct({ Plugins: References, AdditionalPluginDirectories: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))) }));
const Plugin = Schema.fromJsonString(
    Schema.Struct({
        Version: Schema.Int.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))),
        VersionName: Schema.optionalKey(Schema.String),
        Installed: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        Plugins: References,
        nx: Schema.Struct({ packages: Schema.Record(Schema.String, Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optionalKey(Schema.String) })) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ packages: {} }))),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const setVersion = (text: string, version: string, file: string) =>
    Effect.fromResult(SemVer.parse(version)).pipe(
        Effect.filterOrFail((parsed) => !(SemVer.isPrerelease(parsed) || SemVer.hasBuild(parsed))),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} takes a major.minor.patch version alone, not ${version}`)),
        Effect.as(applyEdits(text, modify(text, ['version'], version, {}))),
    );

const matches = ({ manifest }: Host, file: string) => Glob.match(Glob.make(`**/${manifest}`, { dot: true }), file);

const route = (text: string, file: string, hosts = HOSTS.filter((host) => matches(host, file))) =>
    Effect.findFirstFilter(hosts, (host) => Effect.mapBoth(host.read(text, file), { onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`), onSuccess: Option.match({ onNone: () => Result.failVoid, onSome: (fields) => Result.succeed({ ...fields, host }) }) }));

const copy = ({ entries }: Package, to: string) => Effect.forEach(entries, ([name, at]) => Effect.promise(() => cp(at, join(to, name), { dereference: true })), { discard: true });

const zip = Effect.fnUntraced(function* ({ entries }: Pick<Package, 'entries'>, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const sorted = Array.sortWith(entries, ([name]) => name, Order.String).filter(([name]) => extname(name) !== '.map');
    const members = yield* Effect.forEach(sorted, ([name, at]) => Effect.map(fs.stat(at), ({ type, mode }) => ({ name, at, type, mode: mode & (constants.S_IRWXU + constants.S_IRWXG + constants.S_IRWXO) })));
    yield* Stream.fromIterable(members.filter(({ type }) => type === 'File')).pipe(
        Stream.map(({ name, at, mode }) => Zip.fileStream(name, fs.stream(at), { mode })),
        Stream.pipeThroughChannel(Zip.encode()),
        Stream.run(fs.sink(file)),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not write`)),
    );
});

const find = Effect.fnUntraced(function* <A>({ files, project, projectGraph, root, targetName = '' }: Parameters<Parameters<typeof executor>[1]>[1], choose: (found: Package) => A | undefined) {
    const [fs, written] = yield* Effect.all([FileSystem.FileSystem, files]);
    const { tags = [], targets = {} } = project.data;
    const { technologies = [] } = targets[targetName]?.metadata ?? {};
    const host = yield* Effect.fromNullishOr(HOSTS.find((row): row is Package['host'] => row.archive !== undefined && technologies.includes(row.technology)));
    const sources = written.length > 0 ? written : ((yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph)))[project.name] ?? []).map(({ file }) => file);
    const found = yield* Effect.forEach(
        [...written.filter((file) => file.endsWith(host.archive)).map((file) => posix.join(file, host.manifest)), ...sources.filter((file) => matches(host, file))],
        Effect.fnUntraced(function* (file) {
            const folder = posix.join(file, posix.relative(host.manifest, '.'));
            const [at, packed] = [join(root, folder), folder.endsWith(host.archive)];
            const manifest = fs.stream(at).pipe(
                Stream.pipeThroughChannel(Zip.decode()),
                Stream.filter(({ header }) => Glob.match(Glob.make(`{,*/}${host.manifest}`), header.path)),
                Stream.mapEffect(({ body }) => body.pipe(Stream.decodeText, Stream.mkString)),
                Stream.runHead,
                Effect.mapError((cause) => new Cause.UnknownError(cause, `${at} does not read as a zip archive`)),
            );
            const text = packed ? yield* Effect.flatMap(manifest, Effect.fromOption) : yield* fs.readFileString(join(root, file));
            const { version, ...fields } = yield* Effect.flatMap(route(text, join(root, file), [host]), Effect.fromOption);
            const entries = sources.filter((other) => ancestorDirectories(other).includes(folder)).map((other) => [posix.relative(folder, other), join(root, other)] as const);
            return { ...fields, host, version: yield* Effect.fromNullishOr(version), at, packed, text, entries, tags };
        }, Effect.catchNoSuchElement),
    );
    const chosen = Array.getSomes(found).flatMap((each) => Array.fromNullishOr(choose(each)).map((operation) => [each, operation] as const));
    return Array.isReadonlyArrayNonEmpty(chosen) ? chosen : yield* new Cause.NoSuchElementError(`${project.name}:${targetName} finds no ${host.manifest} it takes in what ${written.length > 0 ? 'its builds wrote' : 'its folder holds'}`);
});

// --- [HOSTS] ---------------------------------------------------------------------------

const HOSTS: readonly Host[] = [
    {
        manifest: 'blender_manifest.toml',
        technology: 'blender',
        archive: '.zip',
        lock: 'uv.lock',
        runtime: `uv ${PYTHON.join(' ')} ${quoteShellArg(`import hashlib, os, shutil; print(hashlib.file_digest(open(${BLENDER_EXT_PATH}, 'rb'), 'sha256').hexdigest())`)}`,
        read: (text) =>
            Effect.fromResult(Toml.parse(text)).pipe(
                Effect.flatMap(Schema.decodeUnknownEffect(Extension)),
                Effect.map(({ id, version, platforms, build }) => {
                    const supported = build?.generated?.platforms ?? platforms;
                    return Option.some({ name: id, version, ...(supported !== undefined && { platforms: supported, foreign: !supported.includes(`${BLENDER[platform]}-${arch}`) }) });
                }),
            ),
        write: (text, version) => Effect.map(Effect.fromResult(Toml.parse(text)), (document) => patch(text, { ...document, version })),
        build: { executor: 'extension-build', command: 'blender_ext.py build', help: `uv ${BUILDER.map(quoteShellArg).join(' ')} build --help`, options: (manifest) => ({ manifest, builder: BUILDER }) },
        check: { command: 'blender_ext.py validate', help: `uv ${BUILDER.map(quoteShellArg).join(' ')} validate --help`, argv: ['uv', ...BUILDER, 'validate'] },
        install: {
            command: 'blender --command extension install-file, loaded at the next start',
            help: 'blender --command extension install-file --help',
            run: ({ at, name }, words) =>
                Effect.flatMap(spawn(['blender', '--command', 'extension', 'install-file', '--repo', 'user_default', '--enable', at, ...words], { stdout: 'pipe' }), (stdout) =>
                    new RegExp(`^STATUS (Installed|Reinstalled) "${RegExp.escape(name)}"$`, 'mu').test(stdout) ? Effect.void : new Cause.UnknownError(stdout, `${at}: blender exited 0 without installing it: ${stdout.trim()}`),
                ),
        },
        publish: {
            store: 'https://extensions.blender.org',
            command: 'POST /api/v1/extensions/<id>/versions/upload/',
            credential: 'BLENDER_EXTENSIONS_TOKEN',
            open: ({ at, name, version, platforms = [] }, store, token) =>
                HttpClient.get(`${store}/api/v1/extensions/`).pipe(
                    Effect.flatMap(HttpClientResponse.filterStatusOk),
                    Effect.flatMap(HttpClientResponse.schemaBodyJson(Extensions)),
                    Effect.map(({ data }) => {
                        const listed = data.filter(({ id }) => id === name);
                        const state = `lists ${listed.map((extension) => [extension.version, ...(extension.platforms ?? [])].join(' ')).join(', ') || 'no version'}`;
                        const push = Effect.promise(() => openAsBlob(at)).pipe(
                            Effect.map((archive) => HttpClientRequest.bodyFormDataRecord(HttpClientRequest.post(`${store}/api/v1/extensions/${name}/versions/upload/`), { version_file: new File([archive], basename(at)) })),
                            Effect.flatMap((request) => HttpClient.execute(HttpClientRequest.bearerToken(request, token))),
                            Effect.flatMap(
                                HttpClientResponse.matchStatus({
                                    404: () => Effect.succeed(`holds no extension ${name}, its first version uploads by hand at ${store}/submit/`),
                                    orElse: (response) => Effect.flatMap(HttpClientResponse.filterStatusOk(response), Struct.get('text')),
                                }),
                            ),
                        );
                        return { state, ...(!listed.some((extension) => extension.version === version && Array.difference(platforms, extension.platforms ?? []).length === 0) && { push }) };
                    }),
                ),
        },
    },
    {
        manifest: 'manifest.yml',
        technology: 'yak',
        archive: '.yak',
        configurations: { debug: {} },
        read: (text) => Yaml.parse(text).pipe(Result.getSuccess, Option.flatMap(Schema.decodeUnknownOption(Yak)), Option.map(Struct.pick(['name', 'version'])), Effect.succeed),
        write: (text, version, file) =>
            pipe(
                Option.liftPredicate(parseDocument(text).get('version'), (node) => node instanceof Scalar),
                Option.flatMap(({ range }) => Option.fromNullishOr(range)),
                Effect.fromOption,
                Effect.mapBoth({ onFailure: (cause) => new Cause.UnknownError(cause, `${file} states no version`), onSuccess: ([start, end]) => `${text.slice(0, start)}${version}${text.slice(end)}` }),
            ),
        build: { executor: 'package', command: 'yak build', help: 'yak build --help' },
        pack: Effect.fnUntraced(function* (found, file, { nativeSdks = {}, __unparsed__: words }) {
            const fs = yield* FileSystem.FileSystem;
            const stage = yield* fs.makeTempDirectoryScoped();
            yield* copy(found, stage);
            const sdks = yield* Effect.forEach(
                Record.toEntries(nativeSdks),
                Effect.fnUntraced(function* ([variable, version]) {
                    const header = join(yield* Effect.flatMap(Config.option(Config.String(variable)), Effect.fromOption), version);
                    const stubs = yield* fs.glob('lib/*.tbd', { root: dirname(header) });
                    const libraries = yield* Effect.forEach(stubs, (stub) => Effect.flatMap(fs.readFileString(join(dirname(header), stub)), Schema.decodeEffect(Stub)));
                    return { header, names: libraries.flatMap(({ main_library }) => main_library.install_names) };
                }, Effect.catchNoSuchElement),
            );
            const held = Array.getSomes(sdks);
            const linked = held.some(({ names }) => names.length > 0) ? yield* spawn(['otool', '-L', ...found.entries.map(([, at]) => at)]) : '';
            const sdk = held.find(({ names }) => names.some(({ name }) => linked.includes(`\t${name} (compatibility version `)));
            const tag =
                sdk === undefined
                    ? 'any'
                    : yield* fs.readFileString(sdk.header).pipe(
                          Effect.flatMap((text) => Effect.fromNullishOr(/(?<=^#define VERSION_WITH_PERIODS )\d+\.\d+(?=\.)/mu.exec(text))),
                          Effect.mapBoth({ onFailure: (cause) => new Cause.UnknownError(cause, `${sdk.header} states no VERSION_WITH_PERIODS`), onSuccess: ([release]) => `rh${release.replace('.', '_')}` }),
                      );
            const platforms = Record.values(Record.filter(YAK, (_, os) => found.tags.includes(`os:${os}`)));
            yield* spawn(['yak', 'build', ...(platforms.length === 1 ? ['--platform', ...platforms] : []), ...words], { cwd: stage });
            const retag = (name: string) => name.replace(/(?<=-)(?:any|rh\d+_\d+)(?=-(?:mac|win|any)\.yak$)/iu, (built) => (built.localeCompare(tag, 'en', { numeric: true }) < 0 ? tag : built));
            yield* Effect.forEach(yield* fs.glob('*.yak', { root: stage }), (name) => fs.copyFile(join(stage, name), join(dirname(file), retag(name))), { discard: true });
        }),
        install: { command: 'yak install, loaded at the next start', help: 'yak install --help', platforms: Struct.keys(YAK), run: ({ at, name }, words) => Effect.asVoid(Effect.andThen(spawn(['yak', 'uninstall', name]), spawn(['yak', 'install', at, ...words]))) },
        publish: {
            store: 'https://yak.rhino3d.com',
            command: 'yak push',
            credential: 'YAK_TOKEN',
            open: ({ at, name, version }, store, token, { __unparsed__: words }) =>
                HttpClient.get(`${store}/versions/${name}/${version}`).pipe(
                    Effect.flatMap(HttpClientResponse.matchStatus({ 404: () => Effect.succeed<typeof Distributions.Type>({ distributions: [] }), orElse: (response) => Effect.flatMap(HttpClientResponse.filterStatusOk(response), HttpClientResponse.schemaBodyJson(Distributions)) })),
                    Effect.map(({ distributions }) => ({
                        state: `holds ${distributions.map(Struct.get('filename')).join(', ') || 'no file'} of ${version}`,
                        ...(!distributions.some(({ filename }) => filename.toLowerCase() === basename(at).toLowerCase()) && { push: spawn(['yak', 'push', at, '--source', store, ...words], { env: { YAK_TOKEN: token } }) }),
                    })),
                ),
        },
    },
    {
        manifest: 'manifest.json',
        technology: 'uxp',
        archive: UxpPackage.archive,
        read: (text) => Effect.succeed(Option.map(Schema.decodeOption(UxpManifest.Package)(text), ({ id, version }) => ({ name: id, version: SemVer.format(version) }))),
        write: setVersion,
        build: { executor: 'package', command: 'a .ccx zip' },
        pack: zip,
        install: {
            command: 'a copy into the per-user UXP plug-in folder and a row in the PluginsInfo registry its host reads, replacing its earlier folders and CEP extension, loaded at the next start',
            platforms: UxpPackage.platforms,
            unpacked: true,
            run: Effect.fnUntraced(function* (found) {
                const fs = yield* FileSystem.FileSystem;
                const manifest = yield* Schema.decodeEffect(UxpManifest.Package)(found.text);
                const [{ target, registry, earlier }, plugin, row] = yield* Effect.all([UxpPackage.placement(manifest), fs.makeTempDirectoryScoped(), fs.makeTempFileScoped()]);
                const registries = Option.toArray(registry);
                yield* copy(found, plugin);
                yield* Effect.forEach(registries, ({ text }) => fs.writeFileString(row, text), { discard: true });
                yield* install([[plugin, target], ...registries.map(({ file }) => [row, file] as const)]);
                yield* Effect.forEach(earlier, (at) => fs.remove(at, { recursive: true, force: true }), { discard: true });
            }),
        },
        serve: 'UXP Developer Tools, printing a debugger address per host, reloading on each rebuild, and unloading at exit',
    },
    {
        manifest: 'manifest.json',
        technology: 'chrome',
        archive: '.zip',
        read: (text, file) => Effect.succeed(Option.map(Schema.decodeOption(Chrome)(text), ({ version }) => ({ name: basename(dirname(file), extname(dirname(file))), version }))),
        write: setVersion,
        build: { executor: 'package', command: 'a zip of the extension folder' },
        pack: zip,
        install: {
            command: 'chrome-devtools install_extension and chrome.runtime.reload(), loaded at once and kept past the next start',
            help: 'chrome-devtools --help',
            unpacked: true,
            run: Effect.fnUntraced(function* ({ at }) {
                const call = (...words: readonly string[]) => Effect.flatMap(spawn(['chrome-devtools', ...words, '--output-format', 'json']), (answer) => Effect.mapError(Schema.decodeEffect(Answer)(answer), (cause) => new Cause.UnknownError(cause, `${at}: chrome-devtools ${words[0]}: ${answer.trim()}`)));
                const [folder, status] = yield* Effect.all([Effect.flatMap(FileSystem.FileSystem, (fs) => fs.realPath(at)), spawn(['chrome-devtools', 'status'])]);
                yield* Effect.when(spawn(['chrome-devtools', 'start', '--autoConnect', '--categoryExtensions', '--experimentalIncludeAllPages', '--experimentalDevtools', '--workspace=/']), Effect.succeed(!status.includes('--auto-connect')));
                yield* call('install_extension', folder);
                const { extensions } = yield* call('list_extensions');
                const { id } = yield* Effect.fromNullishOr(extensions?.find(({ path }) => path === folder));
                const url = `chrome-extension://${id}/manifest.json`;
                const { extensionPages } = yield* call('new_page', url, '--background');
                const page = yield* Effect.fromNullishOr(extensionPages?.find((opened) => opened.url === url));
                yield* spawn(['chrome-devtools', 'evaluate_script', '() => chrome.runtime.reload()', '--pageId', `${page.id}`, '--waitForStableDom', 'false']);
            }),
        },
        publish: {
            store: 'https://chrome.google.com/webstore/devconsole',
            command: 'the Chrome Web Store API upload, then publish',
            credential: 'CHROME_WEB_STORE_TOKEN',
            open: Effect.fnUntraced(function* ({ at, version }, store, token, { item }) {
                if (item === undefined) {
                    return { state: 'option item not set, the dashboard gives an item ID to the first version uploaded by hand' };
                }
                const [publisher, client] = yield* Effect.all([Config.NonEmptyString('CHROME_WEB_STORE_PUBLISHER'), HttpClient.HttpClient]);
                const api = HttpClient.filterStatusOk(HttpClient.mapRequest(client, HttpClientRequest.bearerToken(token)));
                const [origin, path] = ['https://chromewebstore.googleapis.com', `publishers/${publisher}/items/${item}`];
                const status = Effect.flatMap(api.get(`${origin}/v2/${path}:fetchStatus`), HttpClientResponse.schemaBodyJson(Status));
                const { publishedItemRevisionStatus, submittedItemRevisionStatus, takenDown, warned } = yield* status;
                const revisions = [publishedItemRevisionStatus, submittedItemRevisionStatus].filter(Predicate.isNotUndefined);
                const held = revisions.filter(({ state }) => !Schema.is(Ended)(state)).flatMap(Struct.get('distributionChannels'));
                const processed = Effect.repeat(status, { schedule: Schedule.spaced('2 seconds'), until: ({ lastAsyncUploadState }) => lastAsyncUploadState !== 'IN_PROGRESS' });
                const push = HttpClientRequest.bodyFile(HttpClientRequest.post(`${origin}/upload/v2/${path}:upload`), at, { contentType: 'application/zip' }).pipe(
                    Effect.flatMap((request) => api.execute(request)),
                    Effect.flatMap(HttpClientResponse.schemaBodyJson(Upload)),
                    Effect.flatMap(({ uploadState }) => (uploadState === 'IN_PROGRESS' ? Effect.map(processed, Struct.get('lastAsyncUploadState')) : Effect.succeed(uploadState))),
                    Effect.filterOrFail(
                        (state) => state === 'SUCCEEDED',
                        (state) => new Cause.UnknownError(state, `${at} uploads to ${store} in state ${state}, so nothing is submitted for review`),
                    ),
                    Effect.andThen(api.post(`${origin}/v2/${path}:publish`)),
                    Effect.flatMap(HttpClientResponse.schemaBodyJson(Submitted)),
                    Effect.map(({ state, warningInfo }) => [state, ...warningInfo.warnings.map(Struct.get('description'))].join(', ')),
                );
                const state = [...revisions.map((revision) => `${revision.distributionChannels.map(Struct.get('crxVersion')).join(' ')} ${revision.state}`), ...Struct.keys(Record.filter({ takenDown, warned }, Boolean))].join(', ');
                return { state: state || 'no version', ...(!held.some(({ crxVersion }) => crxVersion === version) && { push }) };
            }),
        },
    },
    {
        manifest: '.claude-plugin/plugin.json',
        technology: 'claude',
        archive: '.zip',
        read: (text) => Effect.succeed(Schema.decodeOption(Claude)(text)),
        write: setVersion,
        build: { executor: 'package', command: 'a zip of the plugin folder' },
        pack: zip,
    },
    {
        manifest: '*.uproject',
        technology: 'unreal',
        read: (text, file) => Effect.map(Schema.decodeEffect(Project)(text), ({ Plugins, AdditionalPluginDirectories }) => Option.some({ name: basename(file, '.uproject'), folders: ['Plugins', ...AdditionalPluginDirectories], references: Plugins })),
    },
    {
        manifest: '*.uplugin',
        technology: 'unreal',
        archive: '.zip',
        read: (text, file) => Effect.map(Schema.decodeEffect(Plugin)(text), ({ VersionName, Installed, Plugins, nx: { packages } }) => Option.liftPredicate({ name: basename(file, '.uplugin'), ...(VersionName !== undefined && { version: VersionName }), packages, references: Plugins }, () => !Installed)),
        write: (text, version) => Effect.map(Schema.decodeEffect(Plugin)(text), ({ Version }) => applyEdits(text, [...modify(text, ['VersionName'], version, {}), ...modify(text, ['Version'], Version + 1, {})])),
    },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { find, HOSTS, route, zip };
