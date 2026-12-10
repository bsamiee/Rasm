import { CacheControl } from '@rasm/http/message/cache-control';
import { Effect, Record, Schema } from 'effect';
import type { Plugin } from 'vite';
import { App } from '#/app';

// --- [COMPOSITION] ---------------------------------------------------------------------

const assetHeaders = (app: App): Plugin => ({
    name: '@rasm/web-hosting/vite/asset-headers.node',
    apply: 'build',
    applyToEnvironment: (environment) => environment.name === 'client',
    generateBundle() {
        const { base, build } = this.environment.config;
        const { publicAsset, hashedAsset } = Effect.all(Record.map(app.cache, (policy) => Schema.encodeEffect(CacheControl)(policy))).pipe(Effect.runSync);
        this.emitFile({
            type: 'asset',
            fileName: App.workerAssets.headers,
            source: [`${base}*`, ...Record.collect({ ...(app.responses === false ? {} : app.responses.headers('https')), 'Cache-Control': publicAsset }, (name, value) => `  ${name}: ${value}`), `${base}${build.assetsDir}/*`, '  ! Cache-Control', `  Cache-Control: ${hashedAsset}`, ''].join('\n'),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { assetHeaders };
