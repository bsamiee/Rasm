import { join, parse } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Frame } from '@rasm/iconography/frame';
import { Icon } from '@rasm/iconography/icon';
import { Renderer } from '@rasm/iconography/renderer';
import { Theme } from '@rasm/iconography/theme';
import { Array, Cause, Effect, FileSystem, Layer, Predicate, Schema } from 'effect';
import { build, type Plugin, type ResolvedBuildEnvironmentOptions, type UserConfig, type UserConfigFnPromise } from 'vite';
import { checks } from '#/checks';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STORE = { width: 128, padding: 16 } as const;
const INJECTION = { query: /\?.*$/u, global: 'injected' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(
    Schema.Struct({
        minimum_chrome_version: Schema.String,
        icons: Schema.Record(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)), Schema.String),
        background: Schema.Struct({ service_worker: Schema.String }),
        action: Schema.optionalKey(Schema.Struct({ default_popup: Schema.optionalKey(Schema.String) })),
        side_panel: Schema.optionalKey(Schema.Struct({ default_path: Schema.String })),
        options_ui: Schema.optionalKey(Schema.Struct({ page: Schema.String })),
        web_accessible_resources: Schema.Struct({ resources: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);

const Brand = Schema.fromJsonString(Schema.Struct({ config: Schema.Struct({ brand: Schema.String }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const collectAssets = Effect.fnUntraced(function* (directory: string, source: string, icons: (typeof Manifest.Type)['icons']) {
    const [fs, renderer] = yield* Effect.all([FileSystem.FileSystem, Renderer]);
    const localeListing = fs.readDirectory(join(directory, '_locales')).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([] as readonly string[])));
    const [localeEntries, icon, { config }] = yield* Effect.all([localeListing, Icon.fromDirectory(join(directory, 'icons'), 'mark'), Effect.flatMap(fs.readFileString(join(directory, 'package.json')), Schema.decodeEffect(Brand))]);
    const locales = yield* Effect.filter(
        localeEntries,
        (entry) =>
            fs.stat(join(directory, '_locales', entry)).pipe(
                Effect.map((info) => info.type === 'Directory'),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
            ),
        { concurrency: 'unbounded' },
    );
    const theme = yield* Schema.decodeEffect(Theme)({ color: config.brand });
    const assets = yield* Effect.all(
        [
            ...locales.map((locale) => Effect.map(fs.readFile(join(directory, '_locales', locale, 'messages.json')), (file) => ({ fileName: `_locales/${locale}/messages.json`, source: file }))),
            ...Object.entries(icons).map(([size, rawFileName]) => {
                const width = Number(size);
                const frame = width === STORE.width ? Frame.cases.OpticalPad.make({ width, padding: STORE.padding }) : Frame.square(icon.select(width), width);
                const fileName = rawFileName.replace(/^\/+/u, '');
                return Effect.map(renderer.png(icon, { theme, frame }), (file) => ({ fileName, source: file }));
            }),
        ],
        { concurrency: 'unbounded' },
    );
    return [{ fileName: 'manifest.json', source }, ...assets];
});

const bundleInjection = (entry: string, root: string, target: ResolvedBuildEnvironmentOptions['target']) =>
    Effect.tryPromise({
        try: () =>
            build({
                configFile: false,
                root,
                logLevel: 'warn',
                plugins: [checks()],
                build: { write: false, target, minify: true, sourcemap: false, assetsInlineLimit: () => true, lib: { entry, formats: ['iife'], name: INJECTION.global }, rolldownOptions: { output: { codeSplitting: false, exports: 'named' } } },
            }),
        catch: (cause) => new Cause.UnknownError(cause, `${entry} failed to bundle as an injection`),
    }).pipe(
        Effect.map((built) => Array.findFirst(Array.ensure(built), (output) => 'output' in output)),
        Effect.flatMap(Effect.fromOption(() => new Cause.NoSuchElementError(`${entry} bundles into no entry chunk`))),
        Effect.filterOrFail(
            ({ output }) => output.length === 1,
            ({ output }) => new Cause.IllegalArgumentError(`${entry} bundles into ${output.map(({ fileName }) => fileName).join(', ')}, and an injection is one file`),
        ),
        Effect.map(({ output: [chunk] }) => chunk),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const injection = (): Plugin => ({
    name: '@rasm/vite/chrome-extension:injection',
    enforce: 'pre',
    resolveId: {
        order: 'pre',
        filter: { id: /\?injection$/u },
        handler(source, importer, options) {
            return this.resolve(source, importer, options).then((resolved) => (resolved?.external === false ? `\0${resolved.id}` : resolved));
        },
    },
    load: {
        filter: { id: /^\0.*\?injection$/u },
        handler(id) {
            return bundleInjection(id.slice(1).replace(INJECTION.query, ''), this.environment.config.root, this.environment.config.build.target).pipe(
                Effect.tap((chunk) =>
                    Effect.sync(() => {
                        for (const module of chunk.moduleIds) {
                            if (!module.startsWith('\0')) {
                                this.addWatchFile(module.replace(INJECTION.query, ''));
                            }
                        }
                    }),
                ),
                Effect.map(({ code, exports }) => ({
                    code: exports.map((name) => (name === 'default' ? `export default function (...args) { ${code}; return ${INJECTION.global}.default(...args); }` : `export const ${name} = function (...args) { ${code}; return ${INJECTION.global}[${JSON.stringify(name)}](...args); };`)).join('\n'),
                    moduleType: 'js' as const,
                })),
                Effect.runPromise,
            );
        },
    },
});

const chrome = (directory: string): UserConfigFnPromise =>
    Effect.fnUntraced(
        function* () {
            const fs = yield* FileSystem.FileSystem;
            const source = yield* fs.readFileString(join(directory, 'manifest.json'));
            const manifest = yield* Schema.decodeEffect(Manifest)(source);
            const context = yield* Effect.context<Effect.Services<ReturnType<typeof collectAssets>>>();
            const embedded = (manifest.web_accessible_resources ?? []).flatMap(({ resources }) => resources.filter((resource) => resource.endsWith('.html') && !resource.includes('*')));
            const pages = [manifest.action?.default_popup, manifest.side_panel?.default_path, manifest.options_ui?.page, ...embedded].filter(Predicate.isNotUndefined).map((page) => page.replace(/^\/+/u, ''));
            const sw = parse(manifest.background.service_worker.replace(/^\/+/u, ''));
            return {
                build: {
                    target: `chrome${manifest.minimum_chrome_version}`,
                    assetsInlineLimit: () => true,
                    modulePreload: { polyfill: false },
                    sourcemap: true,
                    rolldownOptions: { input: [join(sw.dir, `${sw.name}.ts`), ...pages].map((entry) => join(directory, entry)), output: { entryFileNames: '[name].js', sourcemapExcludeSources: true } },
                },
                plugins: [
                    checks(),
                    injection(),
                    {
                        name: '@rasm/vite/chrome-extension:manifest',
                        generateBundle() {
                            return collectAssets(directory, source, manifest.icons).pipe(Effect.flatMap(Effect.forEach((file) => Effect.sync(() => this.emitFile({ type: 'asset', ...file })), { discard: true })), Effect.runPromiseWith(context));
                        },
                    },
                ],
            } satisfies UserConfig;
        },
        Effect.provide(Layer.provideMerge(Renderer.layer, layer)),
        Effect.runPromise,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { chrome };
