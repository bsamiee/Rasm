import type { CloudflareConfig, WorkerConfig } from '@cloudflare/vite-plugin';
import { bindings } from 'cf/config';
import { Array, Record } from 'effect';
import { CorePaths } from 'miniflare';
import { WebApp } from '#/app';

// --- [TYPES] ---------------------------------------------------------------------------

interface S3Credentials {
    readonly accessKeyId: string;
    readonly secretAccessKey: string;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const mapBinding = (app: WebApp, credentials: S3Credentials, binding: WebApp['env'][string], variable: string) =>
    WebApp.Binding.$match(binding, {
        sqlite: () => bindings.d1({ name: app.resource('production', variable) }),
        postgres: () => bindings.hyperdrive({ id: app.resource('production', variable) }),
        bucket: () => bindings.r2({ name: app.resource('production', variable), dev: { experimentalS3Credentials: credentials } }),
        secret: () => bindings.secret(),
        text: ({ value }) => bindings.text(value),
        json: ({ value }) => bindings.json(value),
    });
const buildWorkerEnv = (app: WebApp, name: string, existing: WorkerConfig['env']) => {
    const credentials: S3Credentials = { accessKeyId: name, secretAccessKey: name };
    return {
        ...(Record.some(app.env, WebApp.Binding.$is('bucket')) && {
            AWS_ENDPOINT_URL_S3: bindings.text(CorePaths.R2_S3),
            AWS_REGION: bindings.text('auto'),
            AWS_ACCESS_KEY_ID: bindings.text(credentials.accessKeyId),
            AWS_SECRET_ACCESS_KEY: bindings.text(credentials.secretAccessKey),
        }),
        ...existing,
        ...Record.map(app.env, (binding, variable) => mapBinding(app, credentials, binding, variable)),
        ASSETS: bindings.assets(),
        [WebApp.bundle.mode]: bindings.text('production' satisfies keyof typeof WebApp.modes),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const cloudflareConfig =
    (app: WebApp, worker: Omit<WorkerConfig, 'name' | 'env'>) =>
    (loaded: CloudflareConfig): CloudflareConfig => {
        const name = app.resource('production');
        const flags = Array.dedupe([...(loaded.worker.compatibilityFlags ?? []), ...(worker.compatibilityFlags ?? [])]);
        return {
            ...loaded,
            worker: {
                ...loaded.worker,
                ...worker,
                name,
                compatibilityFlags: flags.includes('disable_request_signal') ? flags : Array.dedupe([...flags, 'enable_request_signal']),
                env: buildWorkerEnv(app, name, loaded.worker.env),
            },
        };
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { cloudflareConfig };
