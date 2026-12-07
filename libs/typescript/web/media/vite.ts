import { readdir, readFile } from 'node:fs/promises';
import { findPackageJSON } from 'node:module';
import { dirname, extname, join, posix } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Array, Cause, Effect, Function, Option, Order, Record, String, Struct, UndefinedOr } from 'effect';
import type { Plugin } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PDFJS_ASSETS = { path: 'pdfjs', directories: { cMapUrl: 'cmaps', iccUrl: 'iccs', standardFontDataUrl: 'standard_fonts', wasmUrl: 'wasm' } } as const;
const DIRECTORIES = new Set<string>(Record.values(PDFJS_ASSETS.directories));
const MIME_TYPES: Record.ReadonlyRecord<string, string> = {
    '.bcmap': 'application/octet-stream',
    '.icc': 'application/vnd.iccprofile',
    '.js': 'text/javascript; charset=utf-8',
    '.pfb': 'application/octet-stream',
    '.ttf': 'font/ttf',
    '.wasm': 'application/wasm',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSegment = UndefinedOr.liftThrowable(decodeURIComponent);
const readFailed = (target: string) => (cause: unknown) => new Cause.UnknownError(cause, `failed to read ${target}`);
const resolvePdfjsRoot = (configRoot: string): string => dirname(UndefinedOr.getOrThrowWith(findPackageJSON('pdfjs-dist', pathToFileURL(join(configRoot, 'package.json'))) ?? findPackageJSON('pdfjs-dist', import.meta.url), () => new Cause.NoSuchElementError('pdfjs-dist resolves to no package.json')));
const collectDirectoryAssets = (root: string, directory: string) => {
    const folder = join(root, directory);
    return Effect.tryPromise({ try: () => readdir(folder, { withFileTypes: true }), catch: readFailed(folder) }).pipe(
        Effect.flatMap((entries) =>
            Effect.forEach(
                Array.sortWith(
                    entries.filter((entry) => entry.isFile()),
                    Struct.get('name'),
                    Order.String,
                ),
                ({ name }) => {
                    const originalFileName = join(folder, name);
                    return Effect.tryPromise({ try: () => readFile(originalFileName), catch: readFailed(originalFileName) }).pipe(Effect.map((source) => ({ type: 'asset' as const, fileName: posix.join(PDFJS_ASSETS.path, directory, name), originalFileName, source })));
                },
                { concurrency: 'unbounded' },
            ),
        ),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const pdfjs = (): Plugin => ({
    name: '@rasm/media/pdfjs',
    sharedDuringBuild: true,
    applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
    configureServer({ config: { base, root: configRoot }, middlewares }) {
        const root = resolvePdfjsRoot(configRoot);
        const prefix = `${base.endsWith('/') ? base : `${base}/`}${PDFJS_ASSETS.path}/`;
        middlewares.use((request, response, next) => {
            if ((request.method !== 'GET' && request.method !== 'HEAD') || request.url === undefined) {
                next();
                return;
            }
            const [pathname = ''] = request.url.split('?', 1);
            if (!pathname.startsWith(prefix)) {
                next();
                return;
            }
            const [directory, rawFile, extra] = pathname.slice(prefix.length).split('/');
            const file = rawFile === undefined ? undefined : decodeSegment(rawFile);
            if (directory === undefined || file === undefined || extra !== undefined || file === '' || file === '.' || file === '..' || file.includes('/') || file.includes('\\') || file.includes('\0') || !DIRECTORIES.has(directory)) {
                next();
                return;
            }
            const fiber = Effect.runFork(
                Effect.tryPromise({ try: (signal) => readFile(join(root, directory, file), { signal }), catch: Function.constVoid }).pipe(
                    Effect.option,
                    Effect.andThen((source) =>
                        Effect.sync(() => {
                            if (response.writableEnded || response.destroyed) {
                                return;
                            }
                            const content = Option.getOrUndefined(source);
                            if (content === undefined) {
                                next();
                                return;
                            }
                            response
                                .setHeader('Content-Type', MIME_TYPES[String.toLowerCase(extname(file))] ?? 'application/octet-stream')
                                .setHeader('Content-Length', content.byteLength)
                                .setHeader('Cache-Control', 'no-cache')
                                .end(request.method === 'HEAD' ? undefined : content);
                        }),
                    ),
                ),
            );
            response.once('close', () => {
                if (!response.writableEnded) {
                    fiber.interruptUnsafe();
                }
            });
        });
    },
    generateBundle() {
        const root = resolvePdfjsRoot(this.environment.config.root);
        return Effect.forEach([...DIRECTORIES], (directory) => collectDirectoryAssets(root, directory), { concurrency: 'unbounded' }).pipe(
            Effect.andThen((groups) =>
                Effect.sync(() => {
                    for (const asset of groups.flat()) {
                        this.emitFile(asset);
                    }
                }),
            ),
            Effect.runPromise,
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { pdfjs };
