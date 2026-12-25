import { dirname, relative, resolve } from 'node:path';
import process from 'node:process';
import { normalizePath, type Plugin, searchForWorkspaceRoot } from 'vite';

// --- [COMPOSITION] ---------------------------------------------------------------------

const workspace = ({ cacheDir = process.env['CACHE_DIR'] ?? '.cache' }: { readonly cacheDir?: string | undefined } = {}): Plugin => ({
    name: '@rasm/vite/workspace',
    sharedDuringBuild: true,
    config({ root = '.', cacheDir: userCacheDir, experimental }) {
        const folder = resolve(root);
        const top = searchForWorkspaceRoot(folder);
        return { cacheDir: userCacheDir ?? resolve(top, cacheDir, 'vite', 'node_modules', relative(top, folder)), experimental: { importAttributes: experimental?.importAttributes ?? true } };
    },
    options: (options) => ({ ...options, experimental: { lazyBarrel: true, ...options.experimental } }),
    outputOptions(options) {
        const top = searchForWorkspaceRoot(this.environment.config.root);
        return { sourcemapExcludeSources: true, sourcemapPathTransform: (source, map) => normalizePath(relative(top, resolve(dirname(map), source))).replace(/^\.\.\/.*\/(?=node_modules\/)/v, ''), ...options };
    },
    resolveId: {
        order: 'pre',
        filter: { id: /^#[^?]+\?.+/v },
        handler(source, importer, options) {
            const query = source.indexOf('?');
            return this.resolve(source.slice(0, query), importer, options).then((resolved) => (resolved?.external === false ? { ...resolved, id: `${resolved.id}${resolved.id.includes('?') ? '&' : '?'}${source.slice(query + 1)}` } : resolved));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { workspace };
