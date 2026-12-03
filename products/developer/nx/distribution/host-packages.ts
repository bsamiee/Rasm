import { hash } from 'node:crypto';
import { constants, openAsBlob } from 'node:fs';
import { basename, dirname, posix } from 'node:path';
import { arch, platform } from 'node:process';
import { patch } from '@decimalturn/toml-patch';
import type { NodeServices } from '@effect/platform-node/NodeServices';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { inside } from '@rasm/nx/files';
import { install } from '@rasm/nx/install';
import { type executor, type Folder, line, spawned } from '@rasm/nx/runtime';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/packaging';
import { Array, Cause, Config, Effect, FileSystem, Glob, Option, Path, pipe, Result, Schedule, Schema, SemVer, Stream, Struct, UndefinedOr } from 'effect';
import { Toml, Yaml, Zip } from 'effect/encoding';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';
import { parseDocument, Scalar } from 'yaml';

// --- [TYPES] ---------------------------------------------------------------------------

interface Fields {
    readonly name: string;
    readonly version?: string;
    readonly foreign?: boolean;
    readonly platforms?: readonly string[];
    readonly folders?: readonly string[];
    readonly references?: readonly { readonly name: string; readonly enabled: boolean }[];
    readonly installed?: boolean;
    readonly packages?: typeof Linked.Type;
}

interface Found extends Fields {
    readonly host: Host & { readonly archive: string };
    readonly at: string;
    readonly version: string;
    readonly text: string;
    readonly names: readonly string[];
    readonly packed: boolean;
}

interface Stated {
    readonly nativeSdks?: readonly (typeof Folder.Type)[];
    readonly __unparsed__: readonly string[];
}

interface Host {
    readonly manifest: string;
    readonly technology: string;
    readonly archive?: string;
    readonly standalone?: true;
    readonly configurations?: readonly string[];
    readonly lock?: string;
    readonly runtime?: readonly string[];
    readonly outputs?: (fields: Fields) => readonly string[];
    readonly operations?: Partial<
        Record<
            'build' | 'typegen' | 'check' | 'test' | 'pack' | 'install',
            {
                readonly executor?: 'extension-build' | 'package' | 'unreal-build';
                readonly command: string;
                readonly help?: string;
                readonly options?: (target: Fields & Readonly<Record<'root' | 'descriptor' | 'outputPath', string> & Record<'hosts' | 'dependencies' | 'users', readonly string[]>>) => Readonly<Record<string, unknown>>;
            }
        >
    >;
    readonly output: string;
    readonly read: (text: string, file: string) => Effect.Effect<Option.Option<Fields>, Cause.UnknownError>;
    readonly write?: (text: string, version: string, file: string) => Effect.Effect<string, Error>;
    readonly pack?: (folder: Found & { readonly tags: readonly string[] }, file: string, stated: Stated) => Effect.Effect<void, Error, NodeServices>;
    readonly install?: { readonly command: string; readonly help?: string; readonly platforms?: readonly string[]; readonly unpacked?: true; readonly run: (found: Found, words: readonly string[]) => Effect.Effect<void, Error, NodeServices> };
    readonly serve?: string;
    readonly publish?: {
        readonly store: string;
        readonly command: string;
        readonly credential: string;
        readonly held: (found: Found, store: string, token: string) => Effect.Effect<boolean, Error, NodeServices | HttpClient.HttpClient>;
        readonly push: (found: Found, store: string, token: string, stated: Stated) => Effect.Effect<Option.Option<string>, Error, NodeServices | HttpClient.HttpClient>;
    };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PYTHON = ['run', '--no-project', 'python', '-c'] as const;
const LOCATED = "shutil.which('blender_ext.py', os.F_OK)";
const BUILDER = [...PYTHON, `import os, runpy, shutil, sys; sys.argv[0] = ${LOCATED}; runpy.run_path(sys.argv[0], run_name='__main__')`] as const;
const BLENDER: Partial<Record<NodeJS.Platform, string>> = { darwin: 'macos', linux: 'linux', win32: 'windows' };
const YAK: Readonly<Record<string, string>> = { darwin: 'mac', win32: 'win' };
const WEBSTORE = { api: 'https://chromewebstore.googleapis.com', publisher: 'CHROME_WEB_STORE_PUBLISHER' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Platforms = Schema.String.pipe(Schema.Array, Schema.optionalKey);
const Extension = Schema.Struct({ schema_version: Schema.String, id: Schema.String, version: Schema.String, platforms: Platforms, build: Schema.optionalKey(Schema.Struct({ generated: Schema.optionalKey(Schema.Struct({ platforms: Platforms })) })) });
const Listed = Schema.Struct({ data: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, platforms: Platforms })) });
const Yak = Schema.Struct({ name: Schema.String, version: Schema.String, authors: Schema.Array(Schema.String), description: Schema.String });
const Pushed = Schema.Struct({ distributions: Schema.Array(Schema.Struct({ filename: Schema.String })) });
const Stub = Schema.fromJsonString(Schema.Struct({ main_library: Schema.Struct({ install_names: Schema.Array(Schema.Struct({ name: Schema.String })) }) }));
const Chrome = Schema.fromJsonString(Schema.Struct({ manifest_version: Schema.Literal(3), version: Schema.String, key: Schema.optionalKey(Schema.Uint8ArrayFromBase64) }));
const Claude = Schema.fromJsonString(Schema.Struct({ name: Schema.String, version: Schema.String }));
const Revision = Schema.Struct({ distributionChannels: Schema.Array(Schema.Struct({ crxVersion: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Upload = Schema.optionalKey(Schema.Literals(['UPLOAD_STATE_UNSPECIFIED', 'SUCCEEDED', 'IN_PROGRESS', 'FAILED', 'NOT_FOUND']));
const Status = Schema.Struct({ publishedItemRevisionStatus: Revision, submittedItemRevisionStatus: Revision, lastAsyncUploadState: Upload });
const Uploaded = Schema.Struct({ uploadState: Upload });
const References = Schema.Array(Schema.Struct({ name: Schema.String, enabled: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) }).pipe(Schema.encodeKeys({ name: 'Name', enabled: 'Enabled' }))).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Project = Schema.fromJsonString(Schema.Struct({ Plugins: References, AdditionalPluginDirectories: Schema.String.pipe(Schema.Array, Schema.optionalKey) }));
const Linked = Schema.Record(Schema.String, Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optionalKey(Schema.String) }));
const Plugin = Schema.fromJsonString(Schema.Struct({ Version: Schema.optionalKey(Schema.Int), VersionName: Schema.optionalKey(Schema.String), Installed: Schema.optionalKey(Schema.Boolean), Plugins: References, nx: Schema.optionalKey(Schema.Struct({ packages: Linked })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const exact = (text: string, version: string, file: string) =>
    Effect.fromResult(SemVer.parse(version)).pipe(
        Effect.filterOrFail((parsed) => !(SemVer.isPrerelease(parsed) || SemVer.hasBuild(parsed))),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} takes a major.minor.patch version alone, which ${version} is not`)),
        Effect.as(applyEdits(text, modify(text, ['version'], version, {}))),
    );

const retag = Effect.fnUntraced(function* ({ nativeSdks = [] }: Stated, files: readonly string[]) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const stubs = yield* Effect.forEach(Array.getSomes(nativeSdks), (header) =>
        Effect.map(
            fs.glob('*.tbd', { root: path.join(path.dirname(header), 'lib') }),
            Array.map((name) => ({ header, stub: path.join(path.dirname(header), 'lib', name) })),
        ),
    );
    const libraries = yield* Effect.forEach(stubs.flat(), ({ header, stub }) => Effect.map(Effect.flatMap(fs.readFileString(stub), Schema.decodeEffect(Stub)), ({ main_library }) => ({ header, names: main_library.install_names })));
    const linked = libraries.length > 0 && Array.isReadonlyArrayNonEmpty(files) ? yield* spawned(['otool', '-L', ...files]) : '';
    const sdk = Array.findFirst(libraries, ({ names }) => names.some(({ name }) => linked.includes(`\t${name} (compatibility version `)));
    const wanted = yield* Effect.transposeOption(
        Option.map(sdk, ({ header }) =>
            fs.readFileString(header).pipe(
                Effect.flatMap((text) => Effect.fromResult(SemVer.parse(text.replace(/^[^]*^#define VERSION_WITH_PERIODS (?<release>\d+\.\d+)\.[^]*$/mu, '$<release>.0')))),
                Effect.mapError((cause) => new Cause.UnknownError(cause, `${header} states no VERSION_WITH_PERIODS`)),
            ),
        ),
    );
    return (name: string) =>
        Option.map(
            Option.filter(wanted, (release) => !Option.exists(Result.getSuccess(SemVer.parse(name.replace(/^.*-rh(?<major>\d+)_(?<minor>\d+)-(?:mac|win|any)\.yak$/iu, '$<major>.$<minor>.0'))), SemVer.isGreaterThanOrEqualTo(release))),
            ({ major, minor }) => name.replace(/-(?:rh\d+_\d+|any)(?=-(?:mac|win|any)\.yak$)/iu, `-rh${major}_${minor}`),
        );
});

const webstore = Effect.fnUntraced(function* ({ at, text, version }: Found, store: string, token: string) {
    const [{ key }, publisher, client] = yield* Effect.all([
        Effect.mapError(Schema.decodeEffect(Chrome)(text), (cause) => new Cause.UnknownError(cause, `${at} does not decode`)),
        Effect.mapError(Config.NonEmptyString(WEBSTORE.publisher), (cause) => new Cause.UnknownError(cause, `${WEBSTORE.publisher} names no Chrome Web Store publisher`)),
        HttpClient.HttpClient,
    ]);
    const authorized = HttpClient.filterStatusOk(HttpClient.mapRequest(client, HttpClientRequest.bearerToken(token)));
    return Option.map(Option.fromUndefinedOr(key), (bytes) => {
        const item = `publishers/${publisher}/items/${hash('sha256', bytes, 'hex')
            .slice(0, 32)
            .replaceAll(/./gu, (digit) => (Number.parseInt(digit, 16) + 10).toString(36))}`;
        const status = Effect.flatMap(authorized.get(`${WEBSTORE.api}/v2/${item}:fetchStatus`), HttpClientResponse.schemaBodyJson(Status));
        const settled = Effect.map(Effect.repeat(status, { schedule: Schedule.spaced('2 seconds'), until: ({ lastAsyncUploadState }) => lastAsyncUploadState !== 'IN_PROGRESS' }), Struct.get('lastAsyncUploadState'));
        return {
            held: Effect.map(status, ({ publishedItemRevisionStatus, submittedItemRevisionStatus }) => [publishedItemRevisionStatus, submittedItemRevisionStatus].flatMap(Struct.get('distributionChannels')).map(Struct.get('crxVersion')).includes(version)),
            pushed: HttpClientRequest.bodyFile(HttpClientRequest.post(`${WEBSTORE.api}/upload/v2/${item}:upload`), at, { contentType: 'application/zip' }).pipe(
                Effect.flatMap((request) => authorized.execute(request)),
                Effect.flatMap(HttpClientResponse.schemaBodyJson(Uploaded)),
                Effect.flatMap(({ uploadState }) => (uploadState === 'IN_PROGRESS' ? settled : Effect.succeed(uploadState))),
                Effect.timeout('5 minutes'),
                Effect.filterOrFail(
                    (state) => state === 'SUCCEEDED',
                    (state) => new Cause.UnknownError(state, `${at} uploads to ${store} in state ${state}, so nothing is submitted for review`),
                ),
                Effect.andThen(authorized.post(`${WEBSTORE.api}/v2/${item}:publish`)),
                Effect.as(Option.none<string>()),
            ),
        };
    });
});

const route = (file: string, text: string) =>
    Effect.findFirstFilter(
        HOSTS.filter(({ manifest }) => Glob.match(Glob.make(`**/${manifest}`), file)),
        (host) => Effect.map(host.read(text, file), Option.match({ onNone: () => Result.failVoid, onSome: (fields) => Result.succeed({ file, host, fields }) })),
    );

const copy = Effect.fnUntraced(function* ({ at, names }: Pick<Found, 'at' | 'names'>, to: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    return yield* Effect.forEach(names, (name) => {
        const destination = path.join(to, name);
        return fs.makeDirectory(path.dirname(destination), { recursive: true }).pipe(Effect.andThen(fs.copyFile(path.join(at, name), destination)), Effect.as(destination));
    });
});

const zip = Effect.fnUntraced(function* ({ at, names }: Pick<Found, 'at' | 'names'>, file: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const entries = yield* Effect.forEach(names.toSorted(), (name) => Effect.map(fs.stat(path.join(at, name)), (info) => ({ name, info })));
    yield* Stream.fromIterable(entries.filter(({ name, info }) => info.type === 'File' && path.extname(name) !== '.map')).pipe(
        Stream.map(({ name, info }) => Zip.fileStream(name, fs.stream(path.join(at, name)), { mode: info.mode & (constants.S_IRWXU + constants.S_IRWXG + constants.S_IRWXO) })),
        Stream.pipeThroughChannel(Zip.encode()),
        Stream.run(fs.sink(file)),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not write`)),
    );
});

const unzip = (file: string) => Stream.unwrap(FileSystem.FileSystem.useSync((fs) => fs.stream(file))).pipe(Stream.pipeThroughChannel(Zip.decode()));

const find = Effect.fnUntraced(function* <A>({ files, project, projectGraph, root, targetName = '' }: Parameters<Parameters<typeof executor>[1]>[1], choose: (found: Found) => A | undefined) {
    const [fs, path, written] = yield* Effect.all([FileSystem.FileSystem, Path.Path, files]);
    const technologies = project.data.targets?.[targetName]?.metadata?.technologies ?? [];
    const host = yield* Effect.fromOption(Array.findFirst(HOSTS, (row): row is Found['host'] => row.archive !== undefined && technologies.includes(row.technology)));
    const sources = written.length > 0 ? written : ((yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph)))[project.name] ?? []).map(({ file }) => file);
    const found = yield* Effect.forEach(
        [...written.filter((file) => file.endsWith(host.archive)).map((file) => posix.join(file, host.manifest)), ...sources.filter((file) => Glob.match(Glob.make(`**/${host.manifest}`, { dot: true }), file))],
        Effect.fnUntraced(function* (file) {
            const folder = posix.join(file, posix.relative(host.manifest, '.'));
            const [at, packed] = [path.join(root, folder), folder.endsWith(host.archive)];
            const opened = unzip(at).pipe(
                Stream.filter(({ header }) => Glob.match(Glob.make(`{,*/}${host.manifest}`), header.path)),
                Stream.mapEffect(({ body }) => body.pipe(Stream.decodeText, Stream.mkString)),
                Stream.runHead,
                Effect.mapError((cause) => new Cause.UnknownError(cause, `${at} does not read as a zip archive`)),
            );
            const text = packed ? yield* Effect.flatMap(opened, Effect.fromOption) : yield* fs.readFileString(path.join(root, file));
            const { version, ...fields } = yield* Effect.flatMap(host.read(text, path.join(root, file)), Effect.fromOption);
            const held: Found = { ...fields, version: yield* Effect.fromNullishOr(version), host, at, text, packed, names: sources.filter(inside(folder)).map((other) => posix.relative(folder, other)) };
            return held;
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
        output: '.',
        read: (text, file) =>
            Effect.fromResult(Toml.parse(text)).pipe(
                Effect.flatMap(Schema.decodeUnknownEffect(Extension)),
                Effect.mapBoth({
                    onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
                    onSuccess: ({ id, version, platforms, build }) => Option.some({ name: id, version, ...UndefinedOr.match(build?.generated?.platforms ?? platforms, { onUndefined: () => ({}), onDefined: (supported) => ({ platforms: supported, foreign: !supported.includes(`${BLENDER[platform]}-${arch}`) }) }) }),
                }),
            ),
        write: (text, version) => Effect.map(Effect.fromResult(Toml.parse(text)), (document) => patch(text, { ...document, version })),
        lock: 'uv.lock',
        runtime: [line(['uv', ...PYTHON, `import hashlib, os, shutil; print(hashlib.file_digest(open(${LOCATED}, 'rb'), 'sha256').hexdigest())`])],
        operations: {
            build: { executor: 'extension-build', command: 'blender_ext.py build', help: line(['uv', ...BUILDER, 'build', '--help']), options: ({ outputPath, descriptor }) => ({ outputPath, manifest: descriptor, builder: BUILDER }) },
            check: { command: 'blender_ext.py validate', options: ({ root }) => ({ command: line(['uv', ...BUILDER, 'validate', root]) }) },
        },
        install: {
            command: 'blender --command extension install-file',
            help: 'blender --command extension install-file --help',
            run: ({ at, name }, words) =>
                Effect.flatMap(spawned(['blender', '--command', 'extension', 'install-file', '--repo', 'user_default', '--enable', at, ...words], { stdout: 'pipe' }), (stdout) =>
                    new RegExp(`^STATUS (Installed|Reinstalled) "${RegExp.escape(name)}"$`, 'mu').test(stdout) ? Effect.void : new Cause.UnknownError(stdout, `${at}: blender exited 0 without installing it: ${stdout.trim()}`),
                ),
        },
        publish: {
            store: 'https://extensions.blender.org',
            command: 'POST /api/v1/extensions/<id>/versions/upload/',
            credential: 'BLENDER_EXTENSIONS_TOKEN',
            held: ({ name, version, platforms = [] }, store) =>
                HttpClient.get(`${store}/api/v1/extensions/`).pipe(
                    Effect.flatMap(HttpClientResponse.filterStatusOk),
                    Effect.flatMap(HttpClientResponse.schemaBodyJson(Listed)),
                    Effect.map(({ data }) => data.some((extension) => extension.id === name && extension.version === version && Array.difference(platforms, extension.platforms ?? []).length === 0)),
                ),
            push: Effect.fnUntraced(function* ({ at, name }, store, token) {
                const archive = yield* Effect.tryPromise({ try: () => openAsBlob(at), catch: (cause) => new Cause.UnknownError(cause, `${at} does not open`) });
                const request = HttpClientRequest.post(`${store}/api/v1/extensions/${name}/versions/upload/`).pipe(HttpClientRequest.bearerToken(token), HttpClientRequest.bodyFormDataRecord({ version_file: new File([archive], basename(at)) }));
                return yield* Effect.flatMap(
                    HttpClient.execute(request),
                    HttpClientResponse.matchStatus({ 404: () => Effect.succeedSome(`${store} holds no extension ${name}: its first version uploads by hand at ${store}/submit/, and each later version publishes here`), orElse: (response) => Effect.as(HttpClientResponse.filterStatusOk(response), Option.none()) }),
                );
            }),
        },
    },
    {
        manifest: 'manifest.yml',
        technology: 'yak',
        archive: '.yak',
        configurations: ['debug'],
        output: '.',
        read: (text) => Effect.succeed(Option.map(Option.flatMap(Option.liftThrowable(Yaml.parse)(text), Schema.decodeUnknownOption(Yak)), Struct.pick(['name', 'version']))),
        write: (text, version, file) =>
            pipe(
                Option.liftPredicate(parseDocument(text).get('version'), (node) => node instanceof Scalar),
                Option.flatMap(({ range }) => Option.fromNullishOr(range)),
                Effect.fromOption,
                Effect.mapBoth({ onFailure: (cause) => new Cause.UnknownError(cause, `${file} states no version`), onSuccess: ([start, end]) => `${text.slice(0, start)}${version}${text.slice(end)}` }),
            ),
        operations: { build: { executor: 'package', command: 'yak build', help: 'yak build --help' } },
        pack: Effect.fnUntraced(function* (found, file, stated) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const stage = yield* fs.makeTempDirectoryScoped();
            const platforms = Object.entries(YAK).flatMap(([os, name]) => (found.tags.includes(`os:${os}`) ? [name] : []));
            const rename = yield* retag(stated, yield* copy(found, stage));
            yield* spawned(['yak', 'build', ...(platforms.length === 1 ? ['--platform', ...platforms] : []), ...stated.__unparsed__], { cwd: stage });
            yield* Effect.forEach(
                yield* fs.glob('*.yak', { root: stage }),
                (name) =>
                    fs.copyFile(
                        path.join(stage, name),
                        path.join(
                            path.dirname(file),
                            Option.getOrElse(rename(name), () => name),
                        ),
                    ),
                { discard: true },
            );
        }, Effect.scoped),
        install: { command: 'yak install', help: 'yak install --help', platforms: ['darwin', 'win32'], run: ({ at, name }, words) => Effect.asVoid(Effect.andThen(spawned(['yak', 'uninstall', name]), spawned(['yak', 'install', at, ...words]))) },
        publish: {
            store: 'https://yak.rhino3d.com',
            command: 'yak push',
            credential: 'YAK_TOKEN',
            held: ({ at, name, version }, store) =>
                HttpClient.get(`${store}/versions/${name}/${version}`).pipe(
                    Effect.flatMap(HttpClientResponse.matchStatus({ 404: () => Effect.succeed<typeof Pushed.Type>({ distributions: [] }), orElse: (response) => Effect.flatMap(HttpClientResponse.filterStatusOk(response), HttpClientResponse.schemaBodyJson(Pushed)) })),
                    Effect.map(({ distributions }) => distributions.some(({ filename }) => filename.toLowerCase() === basename(at).toLowerCase())),
                ),
            push: Effect.fnUntraced(function* ({ at }, store, token, stated) {
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                const stage = yield* fs.makeTempDirectoryScoped();
                const members = yield* unzip(at).pipe(
                    Stream.filter(({ header }) => header.type === 'File'),
                    Stream.mapEffect(({ header, body }) =>
                        Effect.fromOption(path.resolveWithin(stage, header.path), () => new Cause.UnknownError(header.path, `${at} holds ${header.path}, an entry outside its own root`)).pipe(
                            Effect.tap((to) => fs.makeDirectory(path.dirname(to), { recursive: true })),
                            Effect.tap((to) => Stream.run(body, fs.sink(to))),
                        ),
                    ),
                    Stream.runCollect,
                );
                const rename = yield* retag(stated, members);
                yield* Option.match(rename(basename(at)), {
                    onNone: () => Effect.void,
                    onSome: (name) => new Cause.UnknownError(name, `${at} carries a distribution tag older than ${name}, the tag of the Rhino release its native libraries link the C++ SDK of, so earlier releases would install a package they cannot load; pack it again where that SDK is installed`),
                });
                yield* spawned(['yak', 'push', at, '--source', store, ...stated.__unparsed__], { env: { YAK_TOKEN: token } });
                return Option.none();
            }, Effect.scoped),
        },
    },
    {
        manifest: 'manifest.json',
        technology: 'uxp',
        archive: UxpPackage.archive,
        output: '.',
        read: (text) => Effect.succeed(Option.map(Schema.decodeOption(UxpManifest.Package)(text), ({ id, version }) => ({ name: id, version: SemVer.format(version) }))),
        write: exact,
        operations: { build: { executor: 'package', command: 'a .ccx zip' } },
        pack: zip,
        install: {
            command: "a copy swapped into the per-user UXP plug-in folder, with the plug-in's row swapped into the PluginsInfo registry of a host that reads one, then the removal of its earlier folders and CEP extension",
            platforms: UxpPackage.platforms,
            unpacked: true,
            run: Effect.fnUntraced(function* (found) {
                const fs = yield* FileSystem.FileSystem;
                const manifest = yield* Effect.mapError(Schema.decodeEffect(UxpManifest.Package)(found.text), (cause) => new Cause.UnknownError(cause, `${found.at} holds no UXP manifest`));
                const [{ target, registry, earlier }, plugin] = yield* Effect.all([UxpPackage.placement(manifest), fs.makeTempDirectoryScoped()]);
                yield* copy(found, plugin);
                const staged = yield* Effect.forEach(Option.toArray(registry), ({ file, text }) =>
                    Effect.map(
                        Effect.tap(fs.makeTempFileScoped(), (written) => fs.writeFileString(written, text)),
                        (written) => [written, file] as const,
                    ),
                );
                yield* install([[plugin, target], ...staged]);
                yield* Effect.forEach(earlier, (at) => fs.remove(at, { recursive: true, force: true }), { discard: true });
            }, Effect.scoped),
        },
        serve: 'a client of the UXP Developer Tools service that loads the build into each running host its manifest names, prints the debugger address of each session, reloads it on each rebuild, and unloads it at exit',
    },
    {
        manifest: 'manifest.json',
        technology: 'chrome',
        archive: '.zip',
        output: '.',
        read: (text, file) => Effect.succeed(Option.map(Schema.decodeOption(Chrome)(text), ({ version }) => ({ name: basename(dirname(file), posix.extname(dirname(file))), version }))),
        write: exact,
        operations: { build: { executor: 'package', command: 'a zip of the extension folder' } },
        pack: zip,
        publish: {
            store: 'https://chrome.google.com/webstore/devconsole',
            command: 'the Chrome Web Store API upload, then publish',
            credential: 'CHROME_WEB_STORE_TOKEN',
            held: (found, store, token) => Effect.flatMap(webstore(found, store, token), Option.match({ onNone: () => Effect.succeed(false), onSome: ({ held }) => held })),
            push: (found, store, token) =>
                Effect.flatMap(
                    webstore(found, store, token),
                    Option.match({ onNone: () => Effect.succeedSome(`${found.name} states no key in its manifest.json: its first version uploads by hand at ${store}, then the public key the dashboard shows goes in as key, and each later version publishes here`), onSome: ({ pushed }) => pushed }),
                ),
        },
    },
    {
        manifest: '.claude-plugin/plugin.json',
        technology: 'claude',
        archive: '.zip',
        output: '.',
        read: (text) => Effect.succeed(Schema.decodeOption(Claude)(text)),
        write: exact,
        operations: { build: { executor: 'package', command: 'a zip of the plugin folder' } },
        pack: zip,
    },
    {
        manifest: '*.uproject',
        technology: 'unreal',
        output: 'Saved',
        standalone: true,
        read: (text, file) =>
            Effect.mapBoth(Schema.decodeEffect(Project)(text), {
                onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
                onSuccess: ({ Plugins, AdditionalPluginDirectories = [] }) => Option.some({ name: basename(file, '.uproject'), folders: ['Plugins', ...AdditionalPluginDirectories], references: Plugins }),
            }),
        outputs: ({ folders = [] }) => ['Binaries', ...folders.map((folder) => posix.join(folder, '**', 'Binaries'))],
        operations: {
            build: { executor: 'unreal-build', command: 'UnrealBuildTool', options: ({ descriptor, hosts }) => ({ descriptor, hosts, arguments: ['Development'] }) },
            typegen: { executor: 'unreal-build', command: 'UnrealBuildTool -Mode=GenerateClangDatabase', options: ({ descriptor, hosts, folders }) => ({ descriptor, hosts, arguments: ['DebugGame', '-Mode=GenerateClangDatabase'], databases: folders }) },
            check: { executor: 'unreal-build', command: "UnrealBuildTool's Clang static analyzer", options: ({ descriptor, hosts }) => ({ descriptor, hosts, arguments: ['Development', '-StaticAnalyzer=Default', '-StaticAnalyzerProjectOnly', '-DisableUnity', '-NoPCH'] }) },
        },
    },
    {
        manifest: '*.uplugin',
        technology: 'unreal',
        archive: '.zip',
        output: 'Saved',
        standalone: true,
        read: (text, file) =>
            Effect.mapBoth(Schema.decodeEffect(Plugin)(text), {
                onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
                onSuccess: ({ VersionName, Installed, Plugins, nx }) => Option.some({ name: basename(file, '.uplugin'), ...(VersionName !== undefined && { version: VersionName }), ...(nx !== undefined && { packages: nx.packages }), installed: Installed === true, references: Plugins }),
            }),
        write: (text, version, file) =>
            Effect.mapBoth(Schema.decodeEffect(Plugin)(text), {
                onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
                onSuccess: ({ Version }) => applyEdits(text, [...modify(text, ['VersionName'], version, {}), ...modify(text, ['Version'], (Version ?? 0) + 1, {})]),
            }),
        runtime: ['node -p process.platform+process.arch'],
        operations: {
            build: { executor: 'unreal-build', command: 'AutomationTool BuildPlugin -StrictIncludes', options: ({ outputPath, descriptor, hosts, dependencies, packages = {} }) => ({ descriptor, hosts, dependencies, packages, package: posix.join(outputPath, 'package') }) },
            test: { executor: 'unreal-build', command: 'UnrealEditor-Cmd -ExecCmds="Automation RunTests ^<plug-in name>.;Quit" in each project loading it', options: ({ outputPath, descriptor, hosts }) => ({ descriptor, hosts, arguments: ['Development'], report: posix.join(outputPath, 'report') }) },
            pack: {
                executor: 'unreal-build',
                command: 'the Fab store checks, then one zip per engine of its tracked sources, installed packages, and EngineVersion',
                options: ({ outputPath, descriptor, hosts, dependencies, packages = {} }) => ({ descriptor, hosts, dependencies, packages, builds: posix.join(outputPath, 'package'), archive: posix.join(outputPath, 'archive') }),
            },
            install: { executor: 'unreal-build', command: 'a copy of its BuildPlugin package in the Plugins folder of each project enabling it outside its folders', options: ({ outputPath, descriptor, users }) => ({ descriptor, users, builds: posix.join(outputPath, 'package') }) },
        },
    },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { copy, find, HOSTS, type Host, Linked, route, zip };
