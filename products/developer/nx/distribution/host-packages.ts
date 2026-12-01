import { hash } from 'node:crypto';
import { constants, openAsBlob } from 'node:fs';
import { basename, dirname, posix } from 'node:path';
import { arch, platform } from 'node:process';
import { patch } from '@decimalturn/toml-patch';
import type { ExecutorContext } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { below, line, PLATFORM } from '@rasm/nx/inference';
import { credentialed, installed, packaged } from '@rasm/nx/release';
import { spawned, toml } from '@rasm/nx/runtime';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/packaging';
import { Array, Cause, Config, Duration, Effect, FileSystem, Function, Glob, Option, Path, Predicate, pipe, Record, Result, Schedule, Schema, SemVer, Stream, Struct, UndefinedOr } from 'effect';
import { Yaml, Zip } from 'effect/encoding';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import type { ChildProcessSpawner } from 'effect/process';
import { applyEdits, modify } from 'jsonc-parser';
import { parseDocument, Scalar } from 'yaml';
import { Association, UNREAL } from '#/engine';
import collection from '#/executors.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type Services = FileSystem.FileSystem | Path.Path | ChildProcessSpawner.ChildProcessSpawner;
type Step<A = void> = Effect.Effect<A, Error, Services>;
type Stored<A = void> = Effect.Effect<A, Error, Services | HttpClient.HttpClient>;

interface Fields {
    readonly name: string;
    readonly version?: string;
    readonly foreign?: boolean;
    readonly platforms?: readonly string[];
    readonly folders?: readonly string[];
    readonly references?: readonly { readonly name: string; readonly enabled: boolean }[];
    readonly installed?: boolean;
    readonly packages?: NonNullable<Plugin['nx']>['packages'];
}

interface Found {
    readonly host: Host;
    readonly at: string;
    readonly name: string;
    readonly version: string;
    readonly foreign: boolean;
    readonly platforms: readonly string[];
    readonly text: string;
    readonly names: readonly string[];
    readonly os: readonly string[];
    readonly workspace: string;
}

interface Host {
    readonly manifest: string;
    readonly technology: string;
    readonly archive?: string;
    readonly platforms?: readonly string[];
    readonly standalone?: true;
    readonly hosted?: true;
    readonly configurations?: readonly string[];
    readonly engine?: { readonly fields: readonly string[] };
    readonly operations?: Partial<Record<'typegen' | 'check' | 'test' | 'pack' | 'install', string>>;
    readonly output: string;
    readonly read: (text: string, file: string) => Effect.Effect<Option.Option<Fields>, Cause.UnknownError>;
    readonly write?: (text: string, version: string, file: string) => Effect.Effect<string, Cause.UnknownError>;
    readonly build?: {
        readonly executor: keyof typeof collection.executors;
        readonly command: string;
        readonly help?: string;
        readonly lock?: string;
        readonly runtime?: readonly string[];
        readonly outputs?: (fields: Fields) => readonly string[];
        readonly pack?: (folder: Found, file: string, words: readonly string[]) => Step;
    };
    readonly install?: { readonly command: string; readonly help?: string; readonly platforms?: readonly string[]; readonly unpacked?: true; readonly run: (found: Found, words: readonly string[]) => Step };
    readonly publish?: { readonly store: string; readonly command: string; readonly credential: string; readonly held: (found: Found, store: string, token: string) => Stored<boolean>; readonly push: (found: Found, store: string, token: string, words: readonly string[]) => Stored<Option.Option<string>> };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTENSION = 'blender_manifest.toml';
const PYTHON = ['run', '--no-project', 'python', '-c'] as const;
const LOCATED = "shutil.which('blender_ext.py', os.F_OK)";
const BUILDER = [...PYTHON, `import os, runpy, shutil, sys; sys.argv[0] = ${LOCATED}; runpy.run_path(sys.argv[0], run_name='__main__')`] as const;
const BLENDER: Partial<Record<NodeJS.Platform, string>> = { darwin: 'macos', linux: 'linux', win32: 'windows' };
const YAK: Readonly<Record<string, string>> = { darwin: 'mac', win32: 'win' };
const TAG = /-(?:rh(?<major>\d+)_(?<minor>\d+)|any)-(?<platform>mac|win|any)\.yak$/iu;
const PRESETS = { file: 'CMakePresets.json', vendor: 'rasm.dev/nx-cmake', macro: /\$p?env\{(?<name>\w+)\}/gu } as const;
const NATIVE = { release: /^#define VERSION_WITH_PERIODS (?<major>\d+)\.(?<minor>\d+)\./mu, linked: /^\t(?<name>.+) \(compatibility version [^)]*\)$/gmu } as const;
const ANALYSIS = ['-StaticAnalyzer=Default', '-StaticAnalyzerProjectOnly', '-DisableUnity', '-NoPCH'] as const;
const FOLDERS = { build: 'package', test: 'report', pack: 'archive' } as const;
const CREDENTIALS = { blender: 'BLENDER_EXTENSIONS_TOKEN', yak: 'YAK_TOKEN', chrome: 'CHROME_WEB_STORE_TOKEN' } as const;
const WEBSTORE = { api: 'https://chromewebstore.googleapis.com', publisher: 'CHROME_WEB_STORE_PUBLISHER', poll: Duration.seconds(2), upload: Duration.minutes(5) } as const;

// --- [MODELS] --------------------------------------------------------------------------

const OsTag = Schema.TemplateLiteralParser(['os:', Schema.String]);
const Platforms = Schema.String.pipe(Schema.Array, Schema.optionalKey);
const Extension = Schema.Struct({ schema_version: Schema.String, id: Schema.String, version: Schema.String, platforms: Platforms, build: Schema.optionalKey(Schema.Struct({ generated: Schema.optionalKey(Schema.Struct({ platforms: Platforms })) })) });
const Listed = Schema.Struct({ data: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, platforms: Platforms })) });
const Yak = Schema.Struct({ name: Schema.String, version: Schema.String, authors: Schema.Array(Schema.String), description: Schema.String });
const Pushed = Schema.Struct({ distributions: Schema.Array(Schema.Struct({ filename: Schema.String })) });
const Release = Schema.Struct({ major: Schema.FiniteFromString, minor: Schema.FiniteFromString });
const Presets = Schema.fromJsonString(Schema.Struct({ vendor: Schema.optionalKey(Schema.Struct({ [PRESETS.vendor]: Schema.optionalKey(Schema.Struct({ inputs: Schema.Record(Schema.String, Schema.Array(Schema.String)) })) })) }));
const Stub = Schema.fromJsonString(Schema.Struct({ main_library: Schema.Struct({ install_names: Schema.Array(Schema.Struct({ name: Schema.String })) }) }));
const Chrome = Schema.fromJsonString(Schema.Struct({ manifest_version: Schema.Literal(3), version: Schema.String, key: Schema.optionalKey(Schema.Uint8ArrayFromBase64) }));
const Claude = Schema.fromJsonString(Schema.Struct({ name: Schema.String, version: Schema.String }));
const Revision = Schema.Struct({ distributionChannels: Schema.Array(Schema.Struct({ crxVersion: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Upload = Schema.optionalKey(Schema.Literals(['UPLOAD_STATE_UNSPECIFIED', 'SUCCEEDED', 'IN_PROGRESS', 'FAILED', 'NOT_FOUND']));
const Status = Schema.Struct({ publishedItemRevisionStatus: Revision, submittedItemRevisionStatus: Revision, lastAsyncUploadState: Upload });
const Uploaded = Schema.Struct({ uploadState: Upload });
const References = Schema.Array(Schema.Struct({ name: Schema.String, enabled: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))) }).pipe(Schema.encodeKeys({ name: 'Name', enabled: 'Enabled' }))).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Project = Schema.fromJsonString(Schema.Struct({ FileVersion: Schema.Int, Plugins: References, AdditionalPluginDirectories: Schema.String.pipe(Schema.Array, Schema.optionalKey) }));
const Linked = Schema.Record(Schema.String, Schema.Struct({ project: Schema.String, target: Schema.String, configuration: Schema.optionalKey(Schema.String) })).annotate({
    description: 'Folders of a .uplugin, each mapped to the Nx target that installs a package under it in a folder named for the engine platform',
});
class Plugin extends Schema.Struct({ FileVersion: Schema.Int, Version: Schema.optionalKey(Schema.Int), VersionName: Schema.optionalKey(Schema.String), Installed: Schema.optionalKey(Schema.Boolean), Plugins: References, nx: Schema.optionalKey(Schema.Struct({ packages: Linked })) }).pipe(
    Schema.fromJsonString,
    Schema.Opaque<Plugin>(),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const exact = (text: string, version: string, file: string) =>
    Effect.fromResult(SemVer.parse(version)).pipe(
        Effect.filterOrFail((parsed) => !(SemVer.isPrerelease(parsed) || SemVer.hasBuild(parsed))),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} takes a major.minor.patch version alone, which ${version} is not`)),
        Effect.as(applyEdits(text, modify(text, ['version'], version, {}))),
    );

const versioned = (text: string, pattern: RegExp) => Option.map(Schema.decodeUnknownOption(Release)(pattern.exec(text)?.groups), (parts) => SemVer.make({ ...parts, patch: 0 }));

const tagged = ({ major, minor }: SemVer.SemVer) => `rh${major}_${minor}`;

const older = (name: string, wanted: Option.Option<SemVer.SemVer>) => Option.filter(wanted, (release) => Option.match(versioned(name, TAG), { onNone: () => true, onSome: SemVer.isLessThan(release) }));

const expanded = Effect.fnUntraced(function* (text: string) {
    const names = Array.dedupe(
        text
            .matchAll(PRESETS.macro)
            .flatMap(({ groups }) => Array.fromNullishOr(groups?.['name']))
            .toArray(),
    );
    const values = yield* Effect.forEach(names, (name) =>
        Effect.map(
            credentialed(name),
            Option.map((value) => [name, value] as const),
        ),
    );
    return Option.match(Option.map(Option.all(values), Record.fromEntries), { onNone: () => Result.failVoid, onSome: (named) => Result.succeed(text.replaceAll(PRESETS.macro, (_, name: string) => named[name] ?? '')) });
});

const stubbed = Effect.fnUntraced(function* (version: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const lib = path.join(path.dirname(version), 'lib');
    const stubs = yield* Effect.catchReason(fs.readDirectory(lib), 'PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>()));
    const libraries = yield* Effect.forEach(
        stubs.filter((stub) => path.extname(stub) === '.tbd'),
        (stub) => Effect.flatMap(fs.readFileString(path.join(lib, stub)), Schema.decodeEffect(Stub)),
    );
    const header = yield* Effect.transposeOption(Option.as(Option.liftPredicate(libraries, Array.isReadonlyArrayNonEmpty), fs.readFileString(version)));
    return { version, release: Option.flatMap(header, (text) => versioned(text, NATIVE.release)), names: libraries.flatMap(({ main_library }) => main_library.install_names.map(Struct.get('name'))) };
});

const required = Effect.fnUntraced(function* (workspace: string, files: readonly string[]) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const { vendor } = yield* Effect.flatMap(
        Effect.catchReason(fs.readFileString(path.join(workspace, PRESETS.file)), 'PlatformError', 'NotFound', () => Effect.succeed('{}')),
        Schema.decodeEffect(Presets),
    );
    const versions = yield* Effect.filterMapEffect(Record.values(vendor?.[PRESETS.vendor]?.inputs ?? {}).flat(), expanded);
    const sdks = (yield* Effect.forEach(versions, (version) => stubbed(path.resolve(workspace, version)))).filter(({ names }) => Array.isReadonlyArrayNonEmpty(names));
    const linked = Array.isReadonlyArrayNonEmpty(sdks) && Array.isReadonlyArrayNonEmpty(files) ? yield* Effect.map(spawned(['otool', '-L', ...files]), (printed) => new Set(printed.matchAll(NATIVE.linked).flatMap(({ groups }) => Array.fromNullishOr(groups?.['name'])))) : new Set<string>();
    return yield* Option.match(
        Array.findFirst(sdks, ({ names }) => names.some((name) => linked.has(name))),
        {
            onNone: () => Effect.succeedNone,
            onSome: ({ version, release }) => Effect.asSome(Effect.fromOption(release, () => new Cause.UnknownError(version, `${version} states no VERSION_WITH_PERIODS`))),
        },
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
        const settled = Effect.map(Effect.repeat(status, { schedule: Schedule.spaced(WEBSTORE.poll), until: ({ lastAsyncUploadState }) => lastAsyncUploadState !== 'IN_PROGRESS' }), Struct.get('lastAsyncUploadState'));
        return {
            held: Effect.map(status, ({ publishedItemRevisionStatus, submittedItemRevisionStatus }) => [publishedItemRevisionStatus, submittedItemRevisionStatus].flatMap(Struct.get('distributionChannels')).map(Struct.get('crxVersion')).includes(version)),
            pushed: HttpClientRequest.bodyFile(HttpClientRequest.post(`${WEBSTORE.api}/upload/v2/${item}:upload`), at, { contentType: 'application/zip' }).pipe(
                Effect.flatMap((request) => authorized.execute(request)),
                Effect.flatMap(HttpClientResponse.schemaBodyJson(Uploaded)),
                Effect.flatMap(({ uploadState }) => (uploadState === 'IN_PROGRESS' ? settled : Effect.succeed(uploadState))),
                Effect.timeout(WEBSTORE.upload),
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

const routed = (file: string, text: string) =>
    Effect.findFirstFilter(
        HOSTS.filter(({ manifest }) => Glob.match(Glob.make(`**/${manifest}`), file)),
        (host) => Effect.map(host.read(text, file), Option.match({ onNone: () => Result.failVoid, onSome: (fields) => Result.succeed({ file, host, fields }) })),
    );

const zipped = Effect.fnUntraced(function* ({ at, names }: Pick<Found, 'at' | 'names'>, file: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const entries = yield* Effect.forEach(names.toSorted(), (name) => Effect.map(fs.stat(path.join(at, name)), (info) => ({ name, info })));
    yield* Stream.fromIterable(entries.filter(({ info }) => info.type === 'File')).pipe(
        Stream.map(({ name, info }) => Zip.fileStream(name.split(path.sep).join('/'), fs.stream(path.join(at, name)), { mode: info.mode & (constants.S_IRWXU + constants.S_IRWXG + constants.S_IRWXO) })),
        Stream.pipeThroughChannel(Zip.encode()),
        Stream.run(fs.sink(file)),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not write`)),
    );
});

const archived = (file: string) => Stream.unwrap(FileSystem.FileSystem.useSync((fs) => fs.stream(file))).pipe(Stream.pipeThroughChannel(Zip.decode()));

const entry = (file: string, name: string) =>
    archived(file).pipe(
        Stream.filter(({ header }) => Glob.match(Glob.make(name), header.path)),
        Stream.mapEffect(({ header, body }) =>
            body.pipe(
                Stream.decodeText,
                Stream.mkString,
                Effect.map((text) => ({ at: header.path, text })),
            ),
        ),
        Stream.runHead,
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not read as a zip archive`)),
    );

const extracted = Effect.fnUntraced(function* (file: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const stage = yield* fs.makeTempDirectoryScoped();
    return yield* archived(file).pipe(
        Stream.filter(({ header }) => header.type === 'File'),
        Stream.mapEffect(({ header, body }) =>
            Effect.fromOption(path.resolveWithin(stage, header.path), () => new Cause.UnknownError(header.path, `${file} holds ${header.path}, an entry outside its own root`)).pipe(
                Effect.tap((to) => fs.makeDirectory(path.dirname(to), { recursive: true })),
                Effect.tap((to) => Stream.run(body, fs.sink(to))),
            ),
        ),
        Stream.runCollect,
    );
});

const stated = (host: Host, at: string, text: string, file: string, names: readonly string[], placed: Pick<Found, 'os' | 'workspace'>) =>
    Effect.map(
        host.read(text, file),
        Option.match({
            onNone: () => Result.failVoid,
            onSome: ({ name, version, foreign = false, platforms = [] }) => Result.map(Result.fromNullishOr(version, Function.constVoid), (known): Found => ({ host, at, name, version: known, foreign, platforms, text, names, ...placed })),
        }),
    );

const located = Effect.fnUntraced(function* (context: ExecutorContext) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const { project, target, outputs, files: listed } = yield* packaged(context);
    const node = yield* Effect.fromNullishOr(context.projectGraph.nodes[project]);
    const placed = { workspace: context.root, os: Array.filterMap(node.data.tags ?? [], (tag) => Result.map(Schema.decodeUnknownResult(OsTag)(tag), ([, system]) => system)) };
    const files = listed.map((file) => path.join(context.root, file));
    const rows = HOSTS.filter(({ technology }) => node.data.metadata?.technologies?.includes(technology) === true);
    const sources = Array.isReadonlyArrayNonEmpty(outputs)
        ? files
        : (yield* Effect.tryPromise({ try: () => globWithWorkspaceContext(context.root, [posix.join(node.data.root, '**')]), catch: (cause) => new Cause.UnknownError(cause, `${node.data.root} does not list through the workspace glob`) })).map((file) => path.join(context.root, file));
    const packages = yield* Effect.filterMapEffect(
        Array.cartesian(files, rows).filter(([file, { archive }]) => archive !== undefined && file.endsWith(archive)),
        ([file, host]) => Effect.flatMap(entry(file, `{,*/}${host.manifest}`), Option.match({ onNone: () => Effect.succeed(Result.failVoid), onSome: ({ at, text }) => stated(host, file, text, path.join(file, at), [], placed) })),
    );
    const under = (folder: string) => sources.filter(below(folder)).map((other) => path.relative(folder, other));
    const folders = yield* Effect.filterMapEffect(
        Array.cartesianWith(sources, rows, (file, host) => ({ host, file, folder: path.join(file, path.relative(host.manifest, '.')) })).filter(
            ({ host, file, folder }) => (host.build?.pack !== undefined || host.install?.unpacked === true) && Glob.match(Glob.make(host.manifest), path.relative(folder, file).split(path.sep).join('/')),
        ),
        ({ host, file, folder }) => Effect.flatMap(fs.readFileString(file), (text) => stated(host, folder, text, file, under(folder), placed)),
    );
    return { project, target, outputs, packages, folders };
});

// --- [HOSTS] ---------------------------------------------------------------------------

const HOSTS: readonly Host[] = [
    {
        manifest: EXTENSION,
        technology: 'blender',
        archive: '.zip',
        output: '.',
        read: (text, file) =>
            toml(text, file).pipe(
                Effect.flatMap(Schema.decodeUnknownEffect(Extension)),
                Effect.mapBoth({
                    onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
                    onSuccess: ({ id, version, platforms, build }) => Option.some({ name: id, version, ...UndefinedOr.match(build?.generated?.platforms ?? platforms, { onUndefined: () => ({}), onDefined: (built) => ({ platforms: built, foreign: !built.includes(`${BLENDER[platform]}-${arch}`) }) }) }),
                }),
            ),
        write: (text, version, file) => Effect.map(toml(text, file), (document) => patch(text, { ...document, version })),
        build: {
            executor: 'extension-build',
            command: 'blender_ext.py build',
            help: line(['uv', ...BUILDER, 'build', '--help']),
            lock: 'uv.lock',
            runtime: [line(['uv', ...PYTHON, `import hashlib, os, shutil; print(hashlib.file_digest(open(${LOCATED}, 'rb'), 'sha256').hexdigest())`])],
        },
        operations: { check: 'blender_ext.py validate' },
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
            credential: CREDENTIALS.blender,
            held: ({ name, version, platforms }, store) =>
                HttpClient.get(`${store}/api/v1/extensions/`).pipe(
                    Effect.flatMap(HttpClientResponse.filterStatusOk),
                    Effect.flatMap(HttpClientResponse.schemaBodyJson(Listed)),
                    Effect.map(({ data }) => data.some((listed) => listed.id === name && listed.version === version && Array.difference(platforms, listed.platforms ?? []).length === 0)),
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
        build: {
            executor: 'package',
            command: 'yak build',
            help: 'yak build --help',
            pack: Effect.fnUntraced(function* ({ at, os, names, workspace }, file, words) {
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                const stage = yield* fs.makeTempDirectoryScoped();
                const flags = pipe(
                    Option.liftPredicate(os, Predicate.isTupleOf(1)),
                    Option.flatMap(([system]) => Record.get(YAK, system)),
                    Option.toArray,
                    Array.flatMap((named) => ['--platform', named]),
                );
                const wanted = yield* required(
                    workspace,
                    names.map((name) => path.join(at, name)),
                );
                yield* fs.copy(at, stage);
                yield* spawned(['yak', 'build', ...flags, ...words], { cwd: stage });
                yield* Effect.forEach(
                    (yield* fs.readDirectory(stage)).filter((name) => path.extname(name) === '.yak'),
                    (name) => fs.copyFile(path.join(stage, name), path.join(path.dirname(file), Option.match(older(name, wanted), { onNone: () => name, onSome: (release) => name.replace(TAG, `-${tagged(release)}-$<platform>.yak`) }))),
                    { discard: true },
                );
            }, Effect.scoped),
        },
        install: { command: 'yak install', help: 'yak install --help', platforms: ['darwin', 'win32'], run: ({ at, name }, words) => Effect.asVoid(Effect.andThen(spawned(['yak', 'uninstall', name]), spawned(['yak', 'install', at, ...words]))) },
        publish: {
            store: 'https://yak.rhino3d.com',
            command: 'yak push',
            credential: CREDENTIALS.yak,
            held: ({ at, name, version }, store) =>
                HttpClient.get(`${store}/versions/${name}/${version}`).pipe(
                    Effect.flatMap(HttpClientResponse.matchStatus({ 404: () => Effect.succeed<typeof Pushed.Type>({ distributions: [] }), orElse: (response) => Effect.flatMap(HttpClientResponse.filterStatusOk(response), HttpClientResponse.schemaBodyJson(Pushed)) })),
                    Effect.map(({ distributions }) => distributions.some(({ filename }) => filename.toLowerCase() === basename(at).toLowerCase())),
                ),
            push: Effect.fnUntraced(function* ({ at, workspace }, store, token, words) {
                const wanted = yield* required(workspace, yield* extracted(at));
                yield* Option.match(older(basename(at), wanted), {
                    onNone: () => Effect.void,
                    onSome: (release) =>
                        new Cause.UnknownError(release, `${at} carries a distribution tag older than ${tagged(release)}, the Rhino release of the C++ SDK its native libraries link, so earlier releases would install a package they cannot load; pack it again where the SDK ${PRESETS.file} names is installed`),
                });
                yield* spawned(['yak', 'push', at, '--source', store, ...words], { env: { [CREDENTIALS.yak]: token } });
                return Option.none<string>();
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
        build: { executor: 'package', command: 'a zip archive named .ccx', pack: zipped },
        install: {
            command: "a copy swapped into the per-user UXP plug-in folder, with the plug-in's row swapped into the PluginsInfo registry of a host that reads one, then the removal of its earlier folders and CEP extension",
            platforms: UxpPackage.platforms,
            unpacked: true,
            run: Effect.fnUntraced(function* (found) {
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                const manifest = yield* Effect.mapError(Schema.decodeEffect(UxpManifest.Package)(found.text), (cause) => new Cause.UnknownError(cause, `${found.at} holds no UXP manifest`));
                const [{ target, registry, earlier }, plugin] = yield* Effect.all([UxpPackage.placement(manifest), fs.makeTempDirectoryScoped()]);
                yield* Effect.forEach(
                    found.names.map((file) => [path.join(found.at, file), path.join(plugin, file)] as const),
                    ([from, to]) => Effect.andThen(fs.makeDirectory(path.dirname(to), { recursive: true }), fs.copyFile(from, to)),
                    { discard: true },
                );
                const listed = yield* Effect.forEach(Option.toArray(registry), ({ file, text }) =>
                    Effect.map(
                        Effect.tap(fs.makeTempFileScoped(), (written) => fs.writeFileString(written, text)),
                        (written) => [written, file] as const,
                    ),
                );
                yield* installed([[plugin, target], ...listed]);
                yield* Effect.forEach(earlier, (at) => fs.remove(at, { recursive: true, force: true }), { discard: true });
            }, Effect.scoped),
        },
    },
    {
        manifest: 'manifest.json',
        technology: 'chrome',
        archive: '.zip',
        output: '.',
        read: (text, file) => Effect.succeed(Option.map(Schema.decodeOption(Chrome)(text), ({ version }) => ({ name: basename(dirname(file), posix.extname(dirname(file))), version }))),
        write: exact,
        build: { executor: 'package', command: 'a zip archive of the extension folder', pack: zipped },
        publish: {
            store: 'https://chrome.google.com/webstore/devconsole',
            command: 'the Chrome Web Store API upload, then publish',
            credential: CREDENTIALS.chrome,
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
        build: { executor: 'package', command: 'a zip archive of the plugin folder', pack: zipped },
    },
    {
        manifest: '*.uproject',
        technology: 'unreal',
        output: 'Saved',
        platforms: Object.keys(UNREAL),
        standalone: true,
        hosted: true,
        read: (text, file) =>
            Effect.mapBoth(Schema.decodeEffect(Project)(text), {
                onFailure: (cause) => new Cause.UnknownError(cause, `${file} does not decode`),
                onSuccess: ({ Plugins, AdditionalPluginDirectories = [] }) => Option.some({ name: basename(file, '.uproject'), folders: ['Plugins', ...AdditionalPluginDirectories], references: Plugins }),
            }),
        engine: { fields: Struct.keys(Association.fields) },
        build: { executor: 'unreal-build', command: 'UnrealBuildTool', outputs: ({ folders = [] }) => ['Binaries', ...folders.map((folder) => posix.join(folder, '**', 'Binaries'))] },
        operations: { typegen: 'UnrealBuildTool -Mode=GenerateClangDatabase, which writes compile_commands.json beside it and into each AdditionalPluginDirectories folder outside its own', check: ['UnrealBuildTool', ...ANALYSIS].join(' ') },
    },
    {
        manifest: '*.uplugin',
        technology: 'unreal',
        archive: '.zip',
        output: 'Saved',
        platforms: Object.keys(UNREAL),
        standalone: true,
        hosted: true,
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
        build: { executor: 'unreal-build', command: 'AutomationTool BuildPlugin -StrictIncludes', runtime: [PLATFORM.runtime] },
        operations: {
            test: 'UnrealEditor-Cmd -ExecCmds="Automation RunTests ^<plug-in name>.;Quit" -nullrhi -unattended in each project loading the plug-in, then a read of each test state from the exported report',
            pack: "the Fab store checks, then one zip per engine of the tracked sources with each installed package and that engine's EngineVersion",
            install: 'a copy of the BuildPlugin package into the Plugins folder of each project enabling the plug-in outside its folders',
        },
    },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { ANALYSIS, BUILDER, EXTENSION, type Fields, FOLDERS, HOSTS, type Host, Linked, located, Project, routed, zipped };
