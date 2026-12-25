import { Record } from 'effect';
import type { Plugin } from 'vite';
import type { App } from '#/app';
import { Reserved } from '#/app/reserved';

// --- [OPERATIONS] ----------------------------------------------------------------------

const assetHeaders = (app: App): Plugin => ({
    name: '@rasm/web-hosting/vite/asset-headers.node',
    apply: 'build',
    applyToEnvironment: (environment) => environment.name === 'client',
    generateBundle() {
        const { base, build } = this.environment.config;
        const { publicAsset, hashedAsset } = app.cache;
        this.emitFile({
            type: 'asset',
            fileName: Reserved.workerAssets.headers,
            source: [`${base}*`, ...Record.collect({ ...(app.responses !== false && app.responses.headers('https')), 'Cache-Control': publicAsset.header }, (name, value) => `  ${name}: ${value}`), `${base}${build.assetsDir}/*`, '  ! Cache-Control', `  Cache-Control: ${hashedAsset.header}`, ''].join('\n'),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { assetHeaders };
