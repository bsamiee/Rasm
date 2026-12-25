import { hash } from 'node:crypto';
import { join, posix, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { checks } from '@rasm/vite/checks';
import { emitFiles } from '@rasm/vite/emit-files';
import { workspace } from '@rasm/vite/workspace';
import { Array, Effect, FileSystem, Formatter, Option, Predicate, Record, Schema, SchemaGetter, Struct, UndefinedOr } from 'effect';
import { BuildEnvironment, build, createIdResolver, normalizePath, type PluginOption, resolveConfig, type Rolldown, type UserConfig } from 'vite';
import { ExtensionError } from '#/errors';
import { ExtensionManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const ICONS = 'icons';
const LOCALES = '_locales';
const PACKAGE = 'package.json';

// --- [TYPES] ---------------------------------------------------------------------------

const Path = Schema.NonEmptyString.pipe(Schema.decode({ decode: SchemaGetter.transform((path) => posix.normalize(path).replace(/^\/+/v, '')), encode: SchemaGetter.passthrough() }));
const PackageBrand = Schema.fromJsonString(Schema.Struct({ config: Schema.Struct({ brand: Schema.NonEmptyString }) }));

class BuildManifest extends ExtensionManifest.extend<BuildManifest>('BuildManifest')({
    icons: Schema.Record(Schema.String, Path).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    default_locale: Schema.optionalKey(Schema.NonEmptyString),
    minimum_chrome_version: Schema.optionalKey(Schema.NonEmptyString),
    message_serialization: Schema.optionalKey(Schema.Literals(['json', 'structured_clone'])),
    background: Schema.optionalKey(Schema.Struct({ service_worker: Path, type: Schema.Literal('module') })),
    action: Schema.optionalKey(Schema.Struct({ default_popup: Schema.optionalKey(Path), default_icon: Schema.optionalKey(Schema.Union([Path, Schema.Record(Schema.String, Path)])) })),
    options_page: Schema.optionalKey(Path),
    options_ui: Schema.optionalKey(Schema.Struct({ page: Path })),
    side_panel: Schema.optionalKey(Schema.Struct({ default_path: Path })),
    devtools_page: Schema.optionalKey(Path),
    chrome_url_overrides: Schema.optionalKey(Schema.Record(Schema.String, Path)),
    mime_types_handler: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ handler_url: Path }))),
    sandbox: Schema.optionalKey(Schema.Struct({ pages: Schema.Array(Path) })),
    web_accessible_resources: Schema.Struct({ resources: Schema.Array(Path) }).pipe(Schema.Array, Schema.optionalKey),
}) {
    static readonly #text = (root: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, ExtensionManifest.file)));
    static readonly #decode = Schema.decodeEffect(Schema.fromJsonString(BuildManifest));
    static readonly #inspect = Schema.decodeEffect(Schema.fromJsonString(Schema.Union([BuildManifest, Schema.Struct({ manifest_version: Schema.optionalKey(Schema.Never) })])));
    static readonly #is = Schema.is(BuildManifest);
    static readonly read = (root: string) => Effect.flatMap(BuildManifest.#text(root), BuildManifest.#decode);
    static readonly inspect = (root: string) =>
        Effect.flatMap(BuildManifest.#text(root), BuildManifest.#inspect).pipe(
            Effect.map(Option.liftPredicate(BuildManifest.#is)),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );

    chunks() {
        const pages = [
            this.action?.default_popup,
            this.options_page,
            this.options_ui?.page,
            this.side_panel?.default_path,
            this.devtools_page,
            ...Record.values(this.chrome_url_overrides ?? {}),
            ...Record.values(this.mime_types_handler ?? {}).map(Struct.get('handler_url')),
            ...(this.sandbox?.pages ?? []),
            ...(this.web_accessible_resources ?? []).flatMap(({ resources }) => resources.filter((resource) => /^[^*]+\.html$/v.test(resource))),
        ];
        return [...Array.fromNullishOr(this.background?.service_worker).map((fileName) => ({ id: fileName.replace(/\.js$/v, ''), fileName })), ...Array.dedupe(pages.filter(Predicate.isNotUndefined)).map((id) => ({ id }))];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePackageBrand = Schema.decodeEffect(PackageBrand);

const compile = (
    context: { readonly environment: { readonly config: { readonly root: string; readonly build: { readonly target: NonNullable<UserConfig['build']>['target'] } } }; readonly addWatchFile: (id: string) => void; readonly error: (message: string) => never },
    { entry, plugins, output = {} }: { readonly entry: string; readonly plugins: readonly PluginOption[]; readonly output?: Pick<Rolldown.OutputOptions, 'name' | 'exports'> },
) =>
    Effect.promise(() =>
        build({
            configFile: false,
            root: context.environment.config.root,
            logLevel: 'warn',
            plugins: [checks(), workspace(), ...plugins],
            build: {
                write: false,
                ...UndefinedOr.map(context.environment.config.build.target, (target) => ({ target })),
                sourcemap: false,
                assetsInlineLimit: () => true,
                rolldownOptions: { input: entry, preserveEntrySignatures: output.name === undefined ? false : 'strict', output: { format: 'iife', codeSplitting: false, ...output } },
            },
        }),
    ).pipe(
        Effect.flatMap((built) => Effect.fromOption(Array.findFirst(Array.ensure(built), (result) => 'output' in result))),
        Effect.filterOrFail(
            (result) => result.output.length === 1,
            (result) => context.error(`${entry} built ${result.output.map(Struct.get('fileName')).join(', ')}, where a script takes one output`),
        ),
        Effect.map((result) => result.output[0]),
        Effect.tap(({ moduleIds }) => Effect.sync(() => moduleIds.filter((module) => !module.startsWith('\0')).forEach((module) => context.addWatchFile(module.replace(/\?.*/v, ''))))),
    );

const SCRIPTS = {
    function: (context: Parameters<typeof compile>[0], { entry, plugins }: Pick<Parameters<typeof compile>[1], 'entry' | 'plugins'>) =>
        Effect.map(compile(context, { entry, plugins, output: { name: 'injected', exports: 'named' } }), ({ code, exports }) => exports.map((name) => `${name === 'default' ? 'export default function' : `export const ${name} = function`} (...args) { ${code}; return injected.${name}(...args); }`).join('\n')),
    script: (context: Parameters<typeof compile>[0] & Pick<Rolldown.PluginContext, 'emitFile'>, { entry, plugins }: Pick<Parameters<typeof compile>[1], 'entry' | 'plugins'>) =>
        Effect.map(compile(context, { entry, plugins }), ({ code }) => {
            const fileName = posix.join('scripts', `${posix.parse(normalizePath(entry)).name}-${hash('sha256', code).slice(0, 8)}.js`);
            context.emitFile({ type: 'asset', fileName, source: code });
            return `export const path = ${Formatter.formatJson(fileName)};`;
        }),
};

const drawIcons = Effect.fnUntraced(function* (root: string, { icons, action }: BuildManifest) {
    const [{ chromeIcons }, { IconFamily }, { Resvg }, { IconTheme }] = yield* Effect.promise(() => Promise.all([import('@rasm/iconography/platforms/chrome'), import('@rasm/iconography/family'), import('@rasm/iconography/rendering/resvg.node'), import('@rasm/iconography/rendering/theme')]));
    const [icon, { config }] = yield* Effect.all([IconFamily.load(join(root, ICONS, 'mark.svg')), FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, PACKAGE))).pipe(Effect.flatMap(decodePackageBrand))], { concurrency: 'unbounded' });
    const theme = yield* Schema.decodeEffect(IconTheme.Input)(config.brand);
    const files = yield* chromeIcons(icon, { icons, action: action?.default_icon, theme }).pipe(Effect.provide(Resvg.layer()));
    return Record.toEntries(files).map(([fileName, source]) => ({ type: 'asset', fileName, source }) satisfies Rolldown.EmittedAsset);
});

const extensionVite = Object.assign(
    ({ plugins = [] }: { readonly plugins?: readonly PluginOption[] } = {}): UserConfig => ({
        plugins: [
            checks(),
            workspace(),
            emitFiles({ files: (root) => Effect.map(BuildManifest.read(root), ({ default_locale }) => ({ include: [ExtensionManifest.file, ...Array.fromNullishOr(default_locale).flatMap((locale) => ['*', locale].map((folder) => posix.join(LOCALES, folder, 'messages.json')))] })) }),
            ...plugins,
            {
                name: '@rasm/web-extension/vite.node:scripts',
                enforce: 'pre',
                sharedDuringBuild: true,
                resolveId: {
                    order: 'pre',
                    filter: { id: /\?(?:function|script)$/v },
                    handler(source, importer, options) {
                        return this.resolve(source, importer, { ...options, skipSelf: true }).then((resolved) => (resolved?.external === false ? `\0${resolved.id}` : resolved));
                    },
                },
                load: {
                    filter: { id: /^\0.*\?(?:function|script)$/v },
                    handler(id) {
                        const entry = id.slice(1, id.indexOf('?'));
                        return SCRIPTS[id.endsWith('?script') ? 'script' : 'function'](this, { entry, plugins }).pipe(
                            Effect.map((code) => ({ code, moduleType: 'js' as const })),
                            Effect.runPromise,
                        );
                    },
                },
            },
            {
                name: '@rasm/web-extension/vite.node',
                apply: 'build',
                sharedDuringBuild: true,
                config: ({ root = '.' }) =>
                    BuildManifest.read(resolve(root)).pipe(
                        Effect.map(({ minimum_chrome_version }) => ({ build: { ...UndefinedOr.map(minimum_chrome_version, (version) => ({ target: `chrome${version}` })), assetsInlineLimit: () => true, modulePreload: { polyfill: false }, sourcemap: true, rolldownOptions: { input: [] } } }) satisfies UserConfig),
                        Effect.provide(layer),
                        Effect.runPromise,
                    ),
                configResolved({ root, configFileDependencies }) {
                    configFileDependencies.push(normalizePath(join(root, ExtensionManifest.file)));
                },
                buildStart() {
                    const { root } = this.environment.config;
                    return Effect.gen({ self: this }, function* () {
                        [ExtensionManifest.file, LOCALES, ICONS, PACKAGE].forEach((path) => {
                            this.addWatchFile(join(root, path));
                        });
                        const manifest = yield* BuildManifest.read(root);
                        manifest.chunks().forEach((chunk) => {
                            this.emitFile({ type: 'chunk', ...chunk, id: join(root, chunk.id) });
                        });
                        const iconless = manifest.action?.default_icon === undefined && Record.isEmptyReadonlyRecord(manifest.icons);
                        const icons = iconless ? [] : yield* drawIcons(root, manifest);
                        icons.forEach((icon) => {
                            this.emitFile(icon);
                        });
                    }).pipe(Effect.provide(layer), Effect.runPromise);
                },
            },
        ],
    }),
    {
        entries: Effect.fnUntraced(function* (root: string) {
            return yield* Option.match(yield* BuildManifest.inspect(root), {
                onNone: () => Effect.succeedNone,
                onSome: Effect.fnUntraced(function* (manifest) {
                    const config = yield* ExtensionError.call(root, () => resolveConfig({ root, configLoader: 'native', logLevel: 'silent' }, 'build'), { _tag: 'Unreadable' });
                    const resolveId = createIdResolver(config);
                    const environment = new BuildEnvironment('client', config);
                    return yield* Effect.forEach(manifest.chunks(), ({ id }) => ExtensionError.call(id, () => resolveId(environment, join(root, id)), { _tag: 'Unreadable' }).pipe(Effect.filterOrFail(Predicate.isNotUndefined, () => ExtensionError.of({ _tag: 'Unavailable' }, id))), { concurrency: 'unbounded' });
                }, Effect.asSome),
            });
        }),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { extensionVite };
