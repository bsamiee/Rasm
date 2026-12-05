import type { CloudflareConfig, WorkerConfig } from '@cloudflare/vite-plugin';
import { bindings } from 'cf/config';
import { Array, Record } from 'effect';
import { CorePaths } from 'miniflare';
import { WebApp } from '#/app';

// --- [COMPOSITION] ---------------------------------------------------------------------

const cloudflareConfig =
    (app: WebApp, worker: Omit<WorkerConfig, 'name' | 'env'>) =>
    (loaded: CloudflareConfig): CloudflareConfig => {
        const name = app.resource('production');
        const merged = [...(loaded.worker.compatibilityFlags ?? []), ...(worker.compatibilityFlags ?? [])];
        const compatibilityFlags = Array.dedupe(merged.includes('disable_request_signal') ? merged : [...merged, 'enable_request_signal']);
        return {
            ...loaded,
            worker: {
                ...loaded.worker,
                ...worker,
                name,
                compatibilityFlags,
                env: {
                    ...(Record.some(app.env, WebApp.Binding.$is('bucket')) && {
                        AWS_ENDPOINT_URL_S3: bindings.text(CorePaths.R2_S3),
                        AWS_REGION: bindings.text('auto'),
                        AWS_ACCESS_KEY_ID: bindings.text(name),
                        AWS_SECRET_ACCESS_KEY: bindings.text(name),
                    }),
                    ...loaded.worker.env,
                    ...Record.map(app.env, (binding, variable) =>
                        WebApp.Binding.$match(binding, {
                            sqlite: () => bindings.d1({ name: app.resource('production', variable) }),
                            postgres: () => bindings.hyperdrive({ id: app.resource('production', variable) }),
                            bucket: () => bindings.r2({ name: app.resource('production', variable), dev: { experimentalS3Credentials: { accessKeyId: name, secretAccessKey: name } } }),
                            secret: () => bindings.secret(),
                            text: ({ value }) => bindings.text(value),
                            json: ({ value }) => bindings.json(value),
                        }),
                    ),
                    ASSETS: bindings.assets(),
                    [WebApp.bundle.mode]: bindings.text('production' satisfies keyof typeof WebApp.modes),
                },
            },
        };
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloudflareConfig };
