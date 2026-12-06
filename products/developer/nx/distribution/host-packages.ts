import { constants, openAsBlob } from 'node:fs';
import { cp } from 'node:fs/promises';
import { basename, dirname, extname, join, parse, posix } from 'node:path';
import { arch, platform } from 'node:process';
import { patch } from '@decimalturn/toml-patch';
import type { NodeServices } from '@effect/platform-node/NodeServices';
import { createProjectFileMapUsingProjectGraph } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { install } from '@rasm/nx/install';
import { type executor, spawn } from '@rasm/nx/runtime';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/packaging';
import { Array, Cause, Config, Console, Duration, Effect, FileSystem, Glob, Match, Option, Order, pipe, Predicate, Record, Result, Schedule, Schema, type Scope, SemVer, Stream, String, Struct } from 'effect';
import { Toml, Yaml, Zip } from 'effect/encoding';
import { HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import sharp from 'sharp';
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
    readonly root: string;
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
    readonly parallelism?: false;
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
            options: { readonly __unparsed__: readonly string[] },
        ) => Effect.Effect<{ readonly state: string; readonly push?: Effect.Effect<string, Error | HttpClientError.HttpClientError, NodeServices | HttpClient.HttpClient> }, Error | HttpClientError.HttpClientError, NodeServices | HttpClient.HttpClient>;
    };
    readonly deploy?: Operation & { readonly run: (found: Package, options: { readonly files: readonly string[]; readonly dryRun: boolean }) => Effect.Effect<void, Error, NodeServices | Scope.Scope | HttpClient.HttpClient> };
}

interface Control {
    readonly id: string;
    readonly role: string;
    readonly name?: string;
    readonly value?: string | number;
    readonly url?: string;
    readonly checked?: boolean;
    readonly required?: boolean;
    readonly modal?: boolean;
    readonly children?: readonly Control[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PYTHON = ['run', '--no-project', 'python', '-c'] as const;
const BLENDER_EXT_PATH = "shutil.which('blender_ext.py', os.F_OK)";
const BLENDER_TEST_SUPPORT = 'tests/support/blender';
const BUILDER = [...PYTHON, `import os, runpy, shutil, sys; sys.argv[0] = ${BLENDER_EXT_PATH}; runpy.run_path(sys.argv[0], run_name='__main__')`] as const;
const BLENDER: Partial<Record<NodeJS.Platform, string>> = { darwin: 'macos', linux: 'linux', win32: 'windows' };
const YAK: Readonly<Record<string, string>> = { darwin: 'mac', win32: 'win' };
const DASHBOARD = 'https://chrome.google.com/webstore/devconsole';
const DEVCONSOLE = new URLPattern({ pathname: '/webstore/devconsole/:publisher{/:item([a-p]{32})}?{/edit/:tab}?' });
const LOAD = ['--timeout', `${Duration.toMillis(Duration.minutes(1))}`] as const;
const MODAL = '[aria-modal=true]';
const EXPANDED = '[role=combobox][aria-expanded=true]';
const IMAGES = {
    'Store icon': { drop: 'Store icon', many: false },
    Screenshot: { drop: 'Global screenshots', many: true },
    'Small promo tile': { drop: 'Small promo tile', many: false },
    'Marquee promo tile': { drop: 'Marquee promo tile', many: false },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const BlenderMode = Schema.Literals(['case', 'ui', 'bench']);
const Platforms = Schema.String.pipe(Schema.Array, Schema.optionalKey);
const Extension = Schema.Struct({ id: Schema.String, version: Schema.String, platforms: Platforms, build: Schema.optionalKey(Schema.Struct({ generated: Schema.optionalKey(Schema.Struct({ platforms: Platforms })) })) });
const Extensions = Schema.Struct({ data: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, platforms: Platforms })) });
const Yak = Schema.Struct({ name: Schema.String, version: Schema.String, authors: Schema.Array(Schema.String), description: Schema.String });
const Distributions = Schema.Struct({ distributions: Schema.Array(Schema.Struct({ filename: Schema.String })) });
const Stub = Schema.fromJsonString(Schema.Struct({ main_library: Schema.Struct({ install_names: Schema.Array(Schema.Struct({ name: Schema.String })) }) }));
const Chrome = Schema.fromJsonString(Schema.Struct({ manifest_version: Schema.Literal(3), version: Schema.String, icons: Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) }));
const Control: Schema.Codec<Control> = Schema.Struct({
    id: Schema.String,
    role: Schema.String,
    name: Schema.optionalKey(Schema.String),
    value: Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite])),
    url: Schema.optionalKey(Schema.String),
    checked: Schema.optionalKey(Schema.Boolean),
    required: Schema.optionalKey(Schema.Boolean),
    modal: Schema.optionalKey(Schema.Boolean),
    children: Schema.suspend((): Schema.Codec<Control> => Control).pipe(Schema.Array, Schema.optionalKey),
});
const Answer = Schema.fromJsonString(
    Schema.Struct({
        extensions: Schema.Struct({ id: Schema.String, path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        pages: Schema.Struct({ id: Schema.Int, url: Schema.String, selected: Schema.Boolean }).pipe(Schema.Array, Schema.optionalKey),
        extensionPages: Schema.Struct({ id: Schema.Int, url: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        snapshot: Schema.optionalKey(Control),
    }),
);
const Data = Schema.Literals(['Personally identifiable information', 'Health information', 'Financial and payment information', 'Authentication information', 'Personal communications', 'Location', 'Web history', 'User activity', 'Website content']);
const Store = Schema.fromJsonString(Schema.Struct({ item: Schema.optionalKey(Schema.String), category: Schema.String, description: Schema.String, purpose: Schema.String, justifications: Schema.Record(Schema.String, Schema.String), data: Schema.Array(Data) }));
const Header = Schema.TemplateLiteralParser(['Status: ', Schema.String]);
const Want = Schema.Struct({ kind: Schema.Literals(['said', 'present', 'absent', 'item']), value: Schema.String });
const Settling = Schema.Tuple([Want, Schema.String]).pipe(Schema.fromJsonString);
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

const decodeStore = Schema.decodeEffect(Store, { onExcessProperty: 'error' });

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

const extract = (at: string, member: string) =>
    Effect.flatMap(FileSystem.FileSystem, (fs) =>
        fs.stream(at).pipe(
            Stream.pipeThroughChannel(Zip.decode()),
            Stream.filter(({ header }) => Glob.match(Glob.make(`{,*/}${member}`), header.path)),
            Stream.mapEffect(({ body }) => Stream.mkUint8Array(body)),
            Stream.runHead,
            Effect.mapError((cause) => new Cause.UnknownError(cause, `${at} does not read as a zip archive`)),
            Effect.flatMap(Effect.fromOption),
        ),
    );

const find = Effect.fnUntraced(function* <A>({ files, project, projectGraph, root, targetName = '' }: Parameters<Parameters<typeof executor>[1]>[1], choose: (found: Package) => A | undefined) {
    const [fs, written] = yield* Effect.all([FileSystem.FileSystem, files]);
    const { tags = [], targets = {} } = project.data;
    const { technologies = [] } = targets[targetName]?.metadata ?? {};
    const host = yield* Effect.fromNullishOr(HOSTS.find((row): row is Package['host'] => row.archive !== undefined && technologies.includes(row.technology)));
    const sources = written.length > 0 ? written : ((yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph)))[project.name] ?? []).map(({ file }) => file);
    const found = yield* Effect.forEach(
        [...written.filter((file) => file.endsWith(host.archive) && !posix.basename(file).startsWith('.')).map((file) => posix.join(file, host.manifest)), ...sources.filter((file) => matches(host, file))],
        Effect.fnUntraced(function* (file) {
            const folder = posix.join(file, posix.relative(host.manifest, '.'));
            const [at, packed] = [join(root, folder), folder.endsWith(host.archive)];
            const text = packed ? new TextDecoder().decode(yield* extract(at, host.manifest)) : yield* fs.readFileString(join(root, file));
            const { version, ...fields } = yield* Effect.flatMap(route(text, join(root, file), [host]), Effect.fromOption);
            const entries = sources.filter((other) => ancestorDirectories(other).includes(folder)).map((other) => [posix.relative(folder, other), join(root, other)] as const);
            return { ...fields, host, version: yield* Effect.fromNullishOr(version), at, root: join(root, project.data.root), packed, text, entries, tags };
        }, Effect.catchNoSuchElement),
    );
    const chosen = Array.getSomes(found).flatMap((each) => Array.fromNullishOr(choose(each)).map((operation) => [each, operation] as const));
    return Array.isReadonlyArrayNonEmpty(chosen) ? chosen : yield* new Cause.NoSuchElementError(`${project.name}:${targetName} finds no ${host.manifest} it takes in what ${written.length > 0 ? 'its builds wrote' : 'its folder holds'}`);
});

const alarms = () =>
    [...document.querySelectorAll('[role=alert], [aria-live=assertive], [role=dialog] h4')]
        .filter((node) => node.checkVisibility())
        .map((node) => node.textContent.trim())
        .filter((text) => text.length > 0);

const settle = (raised: typeof alarms, want: typeof Want.Type, key: string) => {
    const { promise, resolve, reject } = Promise.withResolvers<void>();
    const before = raised();
    const showing = () => new Set([...document.querySelectorAll('[role=status], [aria-live]')].filter((node) => node.textContent.trim() === want.value));
    const stale = showing();
    const shows = {
        said: () => {
            const shown = showing();
            stale.forEach((node) => {
                if (!shown.has(node)) {
                    stale.delete(node);
                }
            });
            return [...shown].some((node) => !stale.has(node));
        },
        present: () => document.querySelector(want.value) !== null,
        absent: () => document.querySelector(want.value) === null,
        item: () => new URLPattern({ pathname: want.value }).exec(location.href)?.pathname.groups['item'] !== undefined,
    };
    const check = (observer: MutationObserver) => {
        const alarm = raised().find((text) => !before.includes(text));
        if (shows[want.kind]()) {
            observer.disconnect();
            resolve();
        } else if (alarm !== undefined) {
            observer.disconnect();
            reject(new Error(alarm));
        }
    };
    const observer = new MutationObserver((_, self) => {
        check(self);
    });
    observer.observe(document.documentElement, { subtree: true, childList: true, characterData: true, attributes: true });
    check(observer);
    Reflect.set(globalThis, Symbol.for(key), promise);
};

const devtools = (...words: readonly [string, ...string[]]) =>
    Effect.flatMap(spawn(['chrome-devtools', ...words, '--output-format', 'json']), (printed) => Effect.mapError(Schema.decodeEffect(Answer)(printed), (cause) => new Cause.UnknownError(cause, `chrome-devtools ${words.join(' ')} prints an answer the Answer schema refuses`)));

const connect = Effect.flatMap(spawn(['chrome-devtools', 'status']), (status) => Effect.when(spawn(['chrome-devtools', 'start', '--autoConnect', '--categoryExtensions', '--experimentalIncludeAllPages', '--experimentalDevtools', '--workspace=/']), Effect.succeed(!status.includes('--auto-connect'))));

const flatten = (control: Control): Array.NonEmptyReadonlyArray<Control> => [control, ...(control.children ?? []).flatMap(flatten)];

const read = (page: string) => Effect.flatMap(devtools('take_snapshot', page), ({ snapshot }) => Effect.fromOption(Option.map(Option.fromNullishOr(snapshot), flatten), () => new Cause.NoSuchElementError(`chrome-devtools take_snapshot ${page} prints no snapshot`)));

const named = (page: string, role: string, name: string) =>
    Effect.flatMap(read(page), (controls) =>
        Effect.fromOption(
            Array.findFirst(controls, (control) => control.role === role && control.name === name),
            () => new Cause.NoSuchElementError(`${DASHBOARD} shows no ${role} "${name}"`),
        ),
    );

const act = Effect.fnUntraced(function* (page: string, want: typeof Want.Type, trigger: ReturnType<typeof devtools>) {
    const settling = yield* Schema.encodeEffect(Settling)([want, settle.name]);
    yield* devtools('evaluate_script', `() => (${settle.toString()})(${alarms.toString()}, ...${settling})`, '--pageId', page, '--waitForStableDom', 'false');
    yield* trigger;
    return yield* devtools('evaluate_script', `() => ((_, key) => Reflect.get(globalThis, Symbol.for(key)))(...${settling})`, '--pageId', page, '--waitForStableDom', 'false');
});

const press = (page: string, role: string, name: string, want?: typeof Want.Type) => Effect.flatMap(named(page, role, name), ({ id }) => (want === undefined ? devtools('click', page, id) : act(page, want, devtools('click', page, id))));

const fill = (page: string, name: string, value: string) => Effect.flatMap(named(page, 'textbox', name), ({ id }) => devtools('fill', page, id, value));

const choose = (page: string, name: string, value: string) => Effect.andThen(press(page, 'combobox', name, { kind: 'present', value: EXPANDED }), press(page, 'option', value, { kind: 'absent', value: EXPANDED }));

const pixels = (bytes: Uint8Array, source: string) => Effect.tryPromise({ try: () => sharp(bytes).ensureAlpha().raw().toBuffer({ resolveWithObject: true }), catch: (cause) => new Cause.UnknownError(cause, `sharp decodes no image from ${source}`) });

const identical = Effect.fnUntraced(function* ({ id, url }: Control, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const served = yield* Effect.fromOption(Option.fromNullishOr(url), () => new Cause.NoSuchElementError(`${DASHBOARD} image ${id} states no URL`));
    const original = HttpClient.get(served.replace(/[=][\w-]+$/u, '=s0')).pipe(
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap((response) => response.arrayBuffer),
        Effect.flatMap((buffer) => pixels(new Uint8Array(buffer), served)),
    );
    const [held, wanted] = yield* Effect.all([original, Effect.flatMap(fs.readFile(file), (bytes) => pixels(bytes, file))], { concurrency: 'unbounded' });
    return held.info.width === wanted.info.width && held.info.height === wanted.info.height && held.data.equals(wanted.data);
});

const remove = (page: string, alt: string) => Effect.andThen(press(page, 'button', `Remove image ${alt}`, { kind: 'present', value: MODAL }), press(page, 'button', 'Remove', { kind: 'absent', value: `img[alt=${JSON.stringify(alt)}]` }));

const upload = (page: string, drop: string, file: string, alt: string) =>
    read(page).pipe(
        Effect.flatMap((shown) =>
            Effect.fromOption(
                Array.findFirst(shown, ({ role, name = '' }) => role === 'button' && name.startsWith(drop) && name.endsWith('Drop image here')),
                () => new Cause.NoSuchElementError(`${DASHBOARD} offers no ${drop} drop target`),
            ),
        ),
        Effect.flatMap(({ id }) => act(page, { kind: 'present', value: `img[alt=${JSON.stringify(alt)}]` }, devtools('upload_file', page, id, file))),
    );

const images = (page: string, controls: readonly Control[], files: readonly string[]) =>
    Effect.map(
        Effect.forEach(
            Record.toEntries(IMAGES),
            Effect.fnUntraced(function* ([group, { drop, many }]) {
                const key = String.kebabCase(group);
                const wanted = files.filter((file) => {
                    const { name, ext } = parse(file);
                    return ext === '.png' && (name === key || name.startsWith(`${key}-`));
                });
                const held = controls.filter(({ role, name = '' }) => role === 'image' && (name === group || name.startsWith(`${group} `)));
                const alt = (index: number) => (many ? `${group} ${index + 1}` : group);
                const same = held.length === wanted.length && (yield* Effect.forEach(Array.zip(held, wanted), ([image, file]) => identical(image, file))).every(Boolean);
                return same ? [] : [...held.toReversed().map(({ name = '' }) => ({ said: `remove image ${name}`, apply: remove(page, name) })), ...wanted.map((file, index) => ({ said: `upload ${file} as image ${alt(index)}`, apply: upload(page, drop, file, alt(index)) }))];
            }),
        ),
        Array.flatten,
    );

const settings = (page: string, controls: readonly Control[], fields: Readonly<Record<string, string>>, data: readonly string[]) =>
    controls.flatMap(({ role, name = '', value, checked = false }) =>
        Match.value(role).pipe(
            Match.when('checkbox', () => (checked === (Schema.is(Data)(name) ? data.includes(name) : true) ? [] : [{ said: `${checked ? 'clear' : 'check'} "${name}"`, apply: press(page, 'checkbox', name) }])),
            Match.when(Match.is('textbox', 'combobox'), (kind) => Option.toArray(Option.filter(Record.get(fields, name), (want) => want !== value)).map((want) => ({ said: `set ${kind} "${name}" to ${JSON.stringify(want)}`, apply: { textbox: fill, combobox: choose }[kind](page, name, want) }))),
            Match.orElse(() => []),
        ),
    );

const shownItem = (page: string) =>
    Effect.flatMap(read(page), (controls) =>
        Effect.fromOption(
            Option.flatMapNullishOr(Option.fromNullishOr(Array.headNonEmpty(controls).url), (url) => DEVCONSOLE.exec(url)?.pathname.groups['item']),
            () => new Cause.NoSuchElementError(`${DASHBOARD} shows no item page`),
        ),
    );

const itemStatus = (controls: readonly Control[]) => Array.findFirst(controls, ({ name }) => Option.map(Schema.decodeUnknownOption(Header)(name), ([, state]) => state));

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
        manifest: UxpManifest.file,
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
                const [{ target, registry, earlier }, plugin, row] = yield* Effect.all([UxpPackage.planInstall(manifest), fs.makeTempDirectoryScoped(), fs.makeTempFileScoped()]);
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
        parallelism: false,
        read: (text, file) => Effect.succeed(Option.map(Schema.decodeOption(Chrome)(text), ({ version }) => ({ name: basename(dirname(file), extname(dirname(file))), version }))),
        write: setVersion,
        build: { executor: 'package', command: 'a zip of the extension folder' },
        pack: zip,
        install: {
            command: 'chrome-devtools install_extension and chrome.runtime.reload(), loaded at once and kept past the next start',
            help: 'chrome-devtools --help',
            unpacked: true,
            run: Effect.fnUntraced(function* ({ at }) {
                const [folder] = yield* Effect.all([Effect.flatMap(FileSystem.FileSystem, (fs) => fs.realPath(at)), connect]);
                yield* devtools('install_extension', folder);
                const { extensions } = yield* devtools('list_extensions');
                const { id } = yield* Effect.fromNullishOr(extensions?.find(({ path }) => path === folder));
                const url = `chrome-extension://${id}/manifest.json`;
                const { extensionPages } = yield* devtools('new_page', url, '--background');
                const page = yield* Effect.fromNullishOr(extensionPages?.find((opened) => opened.url === url));
                yield* devtools('evaluate_script', '() => chrome.runtime.reload()', '--pageId', `${page.id}`, '--waitForStableDom', 'false');
            }),
        },
        publish: {
            store: DASHBOARD,
            command: 'the Chrome Web Store API upload, then publish',
            credential: 'CHROME_WEB_STORE_TOKEN',
            open: Effect.fnUntraced(function* ({ at, version, root }, store, token) {
                const file = join(root, 'store.json');
                const { item } = yield* Effect.flatMap(
                    Effect.flatMap(FileSystem.FileSystem, (fs) => fs.readFileString(file)),
                    decodeStore,
                );
                if (item === undefined) {
                    return { state: `${file} states no item, which deploy--chrome creates` };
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
        deploy: {
            command: 'the Developer Dashboard in the running Chrome, creating the item from the first package, setting its listing, privacy fields, and images, then submitting each change for review',
            run: Effect.fnUntraced(function* ({ at, text, root }, { files, dryRun }) {
                const fs = yield* FileSystem.FileSystem;
                const file = join(root, 'store.json');
                const browse = (...path: readonly string[]) => Effect.map(spawn(['gh', 'browse', '--no-browser', ...path], { cwd: root }), String.trim);
                const [declared, { icons }, repository, homepage, privacy, stage] = yield* Effect.all([fs.readFileString(file), Schema.decodeEffect(Chrome)(text), browse(), browse('.'), browse('PRIVACY.md'), fs.makeTempDirectoryScoped(), connect], { concurrency: 'unbounded' });
                const listing = yield* decodeStore(declared);
                const mark = yield* Effect.fromOption(Record.get(icons, '128'), () => new Cause.NoSuchElementError(`${at} names no 128 icon, the store icon`));
                const icon = join(stage, 'store-icon.png');
                yield* Effect.all([Effect.flatMap(HttpClient.get(privacy), HttpClientResponse.filterStatusOk), Effect.flatMap(extract(at, mark), (bytes) => fs.writeFile(icon, bytes))], { concurrency: 'unbounded' });
                const opened = yield* Effect.acquireRelease(
                    Effect.flatMap(devtools('new_page', DASHBOARD, '--background', ...LOAD), ({ pages = [] }) => Effect.fromOption(Array.findFirst(pages, Struct.get('selected')), () => new Cause.NoSuchElementError(`chrome-devtools new_page ${DASHBOARD} selects no page`))),
                    ({ id }) => Effect.orDie(devtools('close_page', `${id}`)),
                );
                const page = `${opened.id}`;
                const publisher = yield* Effect.fromOption(Option.fromNullishOr(DEVCONSOLE.exec(opened.url)?.pathname.groups['publisher']), () => new Cause.NoSuchElementError(`${DASHBOARD} lands on ${opened.url}, which names no publisher`));
                if (listing.item === undefined && dryRun) {
                    return yield* Console.log(`would create an item from ${at} at ${opened.url}, write its ID to ${file}, then set its listing and submit it for review`);
                }
                const create = Effect.gen(function* () {
                    yield* press(page, 'button', 'Add a new item', { kind: 'present', value: MODAL });
                    const uploaded = yield* Effect.exit(act(page, { kind: 'item', value: DEVCONSOLE.pathname }, devtools('upload_file', page, (yield* named(page, 'button', 'Select file')).id, at)));
                    const created = yield* Effect.catch(shownItem(page), (error) => Effect.andThen(uploaded, Effect.fail(error)));
                    yield* fs.writeFileString(file, applyEdits(declared, modify(declared, ['item'], created, { getInsertionIndex: () => 0, formattingOptions: { insertSpaces: true, tabSize: 4, eol: '\n' } })));
                    yield* Console.log(`created item ${created} from ${at}, its ID written to ${file}`);
                    return created;
                });
                const item = listing.item ?? (yield* create);
                const fields: Readonly<Record<string, string>> = {
                    'Description*': listing.description,
                    Category: listing.category,
                    'Homepage URL': homepage,
                    'Support URL': new URL('issues', `${repository}/`).href,
                    'Single purpose description*': listing.purpose,
                    'Privacy policy URL*': privacy,
                    ...Record.mapKeys(listing.justifications, (permission) => `${permission} justification*`),
                };
                const tabs = { listing: (controls: readonly Control[]) => images(page, controls, [...files, icon]), privacy: () => Effect.succeed([]) };
                const open = (tab: keyof typeof tabs) => Effect.andThen(devtools('navigate_page', page, '--url', `${DASHBOARD}/${publisher}/${item}/edit/${tab}`, ...LOAD), read(page));
                const planned = yield* Effect.forEach(
                    Record.toEntries(tabs),
                    Effect.fnUntraced(function* ([tab, offered]) {
                        const controls = yield* open(tab);
                        return { tab, controls, changes: [...settings(page, controls, fields, listing.data), ...(yield* offered(controls))] };
                    }),
                );
                const shown = planned.flatMap(({ controls }) => controls.filter(({ role }) => role === 'textbox' || role === 'combobox'));
                const unstated = shown.filter(({ name = '', value = '', required = false }) => required && value === '' && !Record.has(fields, name)).map(({ name }) => name);
                const unshown = Record.keys(fields).filter((name) => !shown.some((control) => control.name === name));
                const refused = [...(unstated.length > 0 ? [`requires ${unstated.join(', ')}, which ${file} states nothing for`] : []), ...(unshown.length > 0 ? [`shows no field ${unshown.join(', ')}, which ${file} and the builds state`] : [])];
                yield* Effect.when(new Cause.NoSuchElementError(`${DASHBOARD} ${refused.join(', and ')}`), Effect.succeed(refused.length > 0));
                const changed = planned.filter(({ changes }) => changes.length > 0);
                const draft = Option.contains(itemStatus(planned.flatMap(Struct.get('controls'))), 'Draft');
                if (!(draft || listing.item === undefined || changed.length > 0)) {
                    return yield* Console.log(`${item} lists what ${file} and the store images state, so nothing is submitted`);
                }
                if (dryRun) {
                    yield* Effect.forEach(changed.flatMap(Struct.get('changes')), ({ said }) => Console.log(`would ${said}`), { discard: true });
                    return yield* Console.log(`would submit ${item} for review`);
                }
                yield* Effect.forEach(
                    changed,
                    Effect.fnUntraced(function* ({ tab, changes }) {
                        yield* open(tab);
                        yield* Effect.forEach(changes, ({ said, apply }) => Effect.andThen(apply, Console.log(said)), { discard: true });
                        yield* press(page, 'button', 'Save draft', { kind: 'said', value: 'Item saved.' });
                    }),
                    { discard: true },
                );
                yield* press(page, 'button', 'Submit for review', { kind: 'present', value: MODAL });
                const dialog = flatten(
                    yield* Effect.fromOption(
                        Array.findFirst(yield* read(page), ({ role, modal }) => role === 'dialog' && modal === true),
                        () => new Cause.NoSuchElementError(`${DASHBOARD} Submit for review opens no dialog`),
                    ),
                );
                const confirm = yield* Effect.fromOption(
                    Array.findFirst(dialog, ({ role, name }) => role === 'button' && name === 'Submit For Review'),
                    () => new Cause.UnknownError(dialog, `${DASHBOARD} answers Submit for review with ${dialog.flatMap(({ name }) => Array.fromNullishOr(name)).join(' ')}`),
                );
                yield* act(page, { kind: 'absent', value: MODAL }, devtools('click', page, confirm.id));
                return yield* Console.log(`submitted ${item} for review, ${Option.getOrElse(itemStatus(yield* read(page)), () => 'which states no status')}`);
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

export { BlenderMode, BLENDER_TEST_SUPPORT, find, HOSTS, route, zip };
