import { glob, readFile } from 'node:fs/promises';
import { join, posix, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Array, Cause, Effect, Order, Predicate, Record, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { build, normalizePath, type Plugin, type ResolvedBuildEnvironmentOptions, type UserConfig, type UserConfigFnPromise } from 'vite';
import { checks } from '#/checks';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STORE_ICON = { width: 128, padding: 16 } as const;
const INJECTION = { query: /\?.*$/u, global: 'injected' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ExtensionManifest = Schema.fromJsonString(
    Schema.Struct({
        minimum_chrome_version: Schema.optionalKey(Schema.NonEmptyString),
        icons: Schema.optionalKey(Schema.Record(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)), Schema.NonEmptyString)),
        background: Schema.optionalKey(Schema.Struct({ service_worker: Schema.NonEmptyString })),
        action: Schema.optionalKey(Schema.Struct({ default_popup: Schema.optionalKey(Schema.NonEmptyString) })),
        side_panel: Schema.optionalKey(Schema.Struct({ default_path: Schema.NonEmptyString })),
        options_ui: Schema.optionalKey(Schema.Struct({ page: Schema.NonEmptyString })),
        web_accessible_resources: Schema.Struct({ resources: Schema.Array(Schema.NonEmptyString) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);

const PackageBrand = Schema.fromJsonString(Schema.Struct({ config: Schema.Struct({ brand: Schema.NonEmptyString }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeRelative = (entry: string) => posix.normalize(entry.replace(/^\/+/u, ''));

const entryStem = (entry: string) => posix.join(posix.dirname(entry), posix.parse(entry).name);

const readUtf8 = (filePath: string) => Effect.tryPromise({ try: () => readFile(filePath, 'utf-8'), catch: (cause) => new Cause.UnknownError(cause, `failed to read ${filePath}`) });

const renderIcons = Effect.fnUntraced(function* (directory: string, icons: NonNullable<(typeof ExtensionManifest.Type)['icons']>) {
    const entries = Object.entries(icons);
    if (entries.length === 0) {
        return Array.empty<{ readonly fileName: string; readonly source: Uint8Array }>();
    }
    const [{ Frame }, { Icon }, { Renderer }, { Theme }, { layer: nodeServices }] = yield* Effect.tryPromise({
        try: () => Promise.all([import('@rasm/iconography/frame'), import('@rasm/iconography/icon'), import('@rasm/iconography/node/renderer'), import('@rasm/iconography/theme'), import('@effect/platform-node/NodeServices')]),
        catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography icon renderer'),
    });
    const [icon, { config }] = yield* Effect.all([Icon.fromDirectory(join(directory, 'icons'), 'mark').pipe(Effect.provide([nodeServices, Digest.layerWebCrypto])), readUtf8(join(directory, 'package.json')).pipe(Effect.flatMap(Schema.decodeEffect(PackageBrand)))], { concurrency: 'unbounded' });
    const theme = yield* Schema.decodeEffect(Theme)({ color: config.brand });
    const renderer = yield* Effect.provide(Renderer, Renderer.layer);
    return yield* Effect.forEach(
        entries,
        ([size, rawFileName]) => {
            const width = Number(size);
            const frame = width === STORE_ICON.width ? Frame.cases.OpticalPad.make({ width, padding: STORE_ICON.padding }) : Frame.square(icon.select(width), width);
            return Effect.map(renderer.png(icon, { theme, frame }), (source) => ({ fileName: normalizeRelative(rawFileName), source }));
        },
        { concurrency: 'unbounded' },
    );
});

const collectExtensionAssets = Effect.fnUntraced(function* (directory: string, manifestPath: string) {
    const [source, localeFiles] = yield* Effect.all([readUtf8(manifestPath), Effect.tryPromise({ try: () => globalThis.Array.fromAsync(glob('_locales/*/messages.json', { cwd: directory })), catch: (cause) => new Cause.UnknownError(cause, `failed to scan locales in ${directory}`) })], { concurrency: 'unbounded' });
    const manifest = yield* Schema.decodeEffect(ExtensionManifest)(source);
    const [messages, icons] = yield* Effect.all(
        [
            Effect.forEach(
                Array.sort(localeFiles, Order.String),
                (fileName) => {
                    const originalFileName = join(directory, fileName);
                    return Effect.tryPromise({ try: () => readFile(originalFileName), catch: (cause) => new Cause.UnknownError(cause, `failed to read ${originalFileName}`) }).pipe(Effect.map((file) => ({ fileName: normalizePath(fileName), originalFileName, source: file })));
                },
                { concurrency: 'unbounded' },
            ),
            renderIcons(directory, manifest.icons ?? {}),
        ],
        { concurrency: 'unbounded' },
    );
    return [{ fileName: 'manifest.json', originalFileName: manifestPath, source }, ...messages, ...icons];
});

const bundleInjection = (entry: string, root: string, target: ResolvedBuildEnvironmentOptions['target']) =>
    Effect.tryPromise({
        try: () =>
            build({
                configFile: false,
                root,
                logLevel: 'warn',
                plugins: [checks()],
                build: { write: false, target, sourcemap: false, assetsInlineLimit: () => true, lib: { entry, formats: ['iife'], name: INJECTION.global }, rolldownOptions: { output: { codeSplitting: false, exports: 'named' } } },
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

const injectionPlugin = (): Plugin => ({
    name: '@rasm/vite/chrome-extension:injection',
    enforce: 'pre',
    sharedDuringBuild: true,
    resolveId: {
        order: 'pre',
        filter: { id: /\?injection$/u },
        handler(source, importer, options) {
            return this.resolve(source, importer, { ...options, skipSelf: true }).then((resolved) => (resolved?.external === false ? `\0${resolved.id}` : resolved));
        },
    },
    load: {
        filter: { id: /^\0.*\?injection$/u },
        handler(id) {
            const entry = id.slice(1).replace(INJECTION.query, '');
            return bundleInjection(entry, this.environment.config.root, this.environment.config.build.target).pipe(
                Effect.map(({ code, exports, moduleIds }) => {
                    moduleIds
                        .filter((module) => !module.startsWith('\0'))
                        .forEach((module) => {
                            this.addWatchFile(module.replace(INJECTION.query, ''));
                        });
                    return {
                        code: exports.map((name) => (name === 'default' ? `export default function (...args) { ${code}; return ${INJECTION.global}.default(...args); }` : `export const ${name} = function (...args) { ${code}; return ${INJECTION.global}[${JSON.stringify(name)}](...args); };`)).join('\n'),
                        moduleType: 'js' as const,
                        description: `Self-contained IIFE injection wrapper for ${entry}`,
                    };
                }),
                Effect.runPromise,
            );
        },
    },
});

const createExtensionConfig = (root: string, manifestPath: string, manifest: typeof ExtensionManifest.Type): UserConfig => {
    const embedded = (manifest.web_accessible_resources ?? []).flatMap(({ resources }) => resources.filter((resource) => resource.endsWith('.html') && !resource.includes('*')));
    const pages = Array.dedupe([manifest.action?.default_popup, manifest.side_panel?.default_path, manifest.options_ui?.page, ...embedded].filter(Predicate.isNotUndefined).map(normalizeRelative));
    const serviceWorker = manifest.background === undefined ? undefined : entryStem(normalizeRelative(manifest.background.service_worker));
    const input = Record.fromEntries([...(serviceWorker === undefined ? [] : [[serviceWorker, join(root, `${serviceWorker}.ts`)] as const]), ...pages.map((page) => [entryStem(page), join(root, page)] as const)]);
    const hasIcons = Object.keys(manifest.icons ?? {}).length > 0;
    return {
        build: {
            ...(manifest.minimum_chrome_version !== undefined && { target: `chrome${manifest.minimum_chrome_version}` }),
            assetsInlineLimit: () => true,
            modulePreload: { polyfill: false },
            sourcemap: true,
            rolldownOptions: { input, output: { entryFileNames: '[name].js' } },
        },
        plugins: [
            checks(),
            injectionPlugin(),
            {
                name: '@rasm/vite/chrome-extension:manifest',
                sharedDuringBuild: true,
                configResolved(config) {
                    const dependency = normalizePath(manifestPath);
                    if (!config.configFileDependencies.includes(dependency)) {
                        config.configFileDependencies.push(dependency);
                    }
                },
                buildStart() {
                    this.addWatchFile(manifestPath);
                    this.addWatchFile(join(root, '_locales'));
                    if (hasIcons) {
                        this.addWatchFile(join(root, 'package.json'));
                        this.addWatchFile(join(root, 'icons'));
                    }
                },
                generateBundle() {
                    return Effect.gen({ self: this }, function* () {
                        (yield* collectExtensionAssets(root, manifestPath)).forEach((asset) => {
                            this.emitFile({ type: 'asset', ...asset });
                        });
                    }).pipe(Effect.runPromise);
                },
            },
        ],
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const chrome = (directory: string): UserConfigFnPromise =>
    Effect.fnUntraced(function* () {
        const root = resolve(directory);
        const manifestPath = fileURLToPath(import.meta.resolve(pathToFileURL(join(root, 'manifest.json')).href));
        const manifest = yield* readUtf8(manifestPath).pipe(Effect.flatMap(Schema.decodeEffect(ExtensionManifest)));
        return createExtensionConfig(root, manifestPath, manifest);
    }, Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export { chrome };
