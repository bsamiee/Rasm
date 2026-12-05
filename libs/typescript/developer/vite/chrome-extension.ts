import { join, parse } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Frame } from '@rasm/iconography/rendering/frame';
import { Palette } from '@rasm/iconography/rendering/palette';
import { Renderer } from '@rasm/iconography/rendering/renderer';
import { Icon } from '@rasm/iconography/source/icon';
import { Array, Cause, Effect, FileSystem, Layer, Predicate, Record, Schema } from 'effect';
import { build, type Plugin, type ResolvedBuildEnvironmentOptions, type Rolldown, type UserConfig, type UserConfigFnPromise } from 'vite';
import { checks } from '#/checks';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STORE = { width: 128, padding: 16 } as const;
const INJECTION = { query: /\?.*$/u, global: 'injected' } as const;
const SERVICES = Layer.provideMerge(Renderer.layer, layer);

// --- [MODELS] --------------------------------------------------------------------------

const Manifest = Schema.fromJsonString(
    Schema.Struct({
        minimum_chrome_version: Schema.String,
        icons: Schema.Record(Schema.String, Schema.String),
        background: Schema.Struct({ service_worker: Schema.String }),
        action: Schema.optionalKey(Schema.Struct({ default_popup: Schema.optionalKey(Schema.String) })),
        side_panel: Schema.optionalKey(Schema.Struct({ default_path: Schema.String })),
        options_ui: Schema.optionalKey(Schema.Struct({ page: Schema.String })),
        web_accessible_resources: Schema.Struct({ resources: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);

const Brand = Schema.fromJsonString(Schema.Struct({ config: Schema.Struct({ brand: Schema.String }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const emitted = Effect.fnUntraced(function* (directory: string, source: string, icons: Readonly<Record<string, string>>) {
    const [fs, renderer] = yield* Effect.all([FileSystem.FileSystem, Renderer]);
    const [locales, icon, { config }] = yield* Effect.all([fs.readDirectory(join(directory, '_locales')), Icon.fromDirectory(join(directory, 'icons'), 'mark'), Effect.flatMap(fs.readFileString(join(directory, 'package.json')), Schema.decodeEffect(Brand))]);
    const palette = yield* Schema.decodeEffect(Palette)({ color: config.brand });
    const assets = yield* Effect.all(
        [
            ...locales.map((locale) => Effect.map(fs.readFile(join(directory, '_locales', locale, 'messages.json')), (file) => ({ fileName: `_locales/${locale}/messages.json`, source: file }))),
            ...Record.collect(icons, (size, fileName) => {
                const width = Number(size);
                const frame = width === STORE.width ? Frame.cases.OpticalPad.make({ width, padding: STORE.padding }) : Frame.cases.PixelGrid.make({ width });
                return Effect.map(renderer.png(icon, { palette, frame }), (file) => ({ fileName, source: file }));
            }),
        ],
        { concurrency: 'unbounded' },
    );
    return [{ fileName: 'manifest.json', source }, ...assets];
});

const bundled = (entry: string, target: ResolvedBuildEnvironmentOptions['target']) =>
    Effect.promise(() =>
        build({
            configFile: false,
            logLevel: 'warn',
            plugins: [checks()],
            build: { write: false, target, minify: true, sourcemap: false, assetsInlineLimit: () => true, lib: { entry, formats: ['iife'], name: INJECTION.global }, rolldownOptions: { output: { codeSplitting: false, exports: 'named' } } },
        }),
    ).pipe(
        Effect.map((built) => Array.findFirst(Array.ensure(built), (output) => 'output' in output)),
        Effect.flatMap(Effect.fromOption(() => new Cause.NoSuchElementError(`${entry} bundles into no entry chunk`))),
        Effect.filterOrFail(
            ({ output }) => output.length === 1,
            ({ output }) => new Cause.IllegalArgumentError(`${entry} bundles into ${output.map(({ fileName }) => fileName).join(', ')}, and an injection is one file`),
        ),
        Effect.map(({ output: [chunk] }) => chunk),
    );

const wrapped = ({ code, exports }: Rolldown.OutputChunk): string => exports.map((name) => `export const ${name} = function (...args) { ${code}; return ${INJECTION.global}.${name}(...args); };`).join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

const injection = (): Plugin => ({
    name: '@rasm/vite/injection',
    enforce: 'pre',
    resolveId: {
        order: 'pre',
        filter: { id: /\?injection$/u },
        handler(source, importer) {
            return this.resolve(source, importer).then((resolved) => resolved && `\0${resolved.id}`);
        },
    },
    load: {
        filter: { id: /^\0.*\?injection$/u },
        handler(id) {
            return bundled(id.slice(1).replace(INJECTION.query, ''), this.environment.config.build.target).pipe(
                Effect.tap((chunk) => Effect.sync(() => chunk.moduleIds.forEach((module) => this.addWatchFile(module.replace(INJECTION.query, ''))))),
                Effect.map((chunk) => ({ code: wrapped(chunk), moduleType: 'js' as const })),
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
            const context = yield* Effect.context<Effect.Services<ReturnType<typeof emitted>>>();
            const embedded = (manifest.web_accessible_resources ?? []).flatMap(({ resources }) => resources.filter((resource) => resource.endsWith('.html')));
            const pages = [manifest.action?.default_popup, manifest.side_panel?.default_path, manifest.options_ui?.page, ...embedded].filter(Predicate.isNotUndefined);
            return {
                build: {
                    target: `chrome${manifest.minimum_chrome_version}`,
                    assetsInlineLimit: () => true,
                    modulePreload: { polyfill: false },
                    sourcemap: true,
                    rolldownOptions: { input: [`${parse(manifest.background.service_worker).name}.ts`, ...pages].map((entry) => join(directory, entry)), output: { entryFileNames: '[name].js', sourcemapExcludeSources: true } },
                },
                plugins: [
                    checks(),
                    injection(),
                    {
                        name: 'manifest',
                        generateBundle(this: Rolldown.PluginContext): Promise<void> {
                            return emitted(directory, source, manifest.icons).pipe(Effect.flatMap(Effect.forEach((file) => Effect.sync(() => this.emitFile({ type: 'asset', ...file })))), Effect.asVoid, Effect.runPromiseWith(context));
                        },
                    },
                ],
            } satisfies UserConfig;
        },
        Effect.provide(SERVICES),
        Effect.runPromise,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { chrome };
