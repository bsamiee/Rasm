import { join } from 'node:path/posix';
import process from 'node:process';
import { Config, Effect, Record, type Redacted } from 'effect';
import { HttpStatus } from 'effect/http';
import { WebApp } from '#/app';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface ContainerRuntime {
    readonly version: string;
    readonly sourceBase?: string;
    readonly checksums?: Readonly<Record<'x64' | 'arm64', `sha256:${string}`>>;
}
interface PlanContainerOptions {
    readonly app: WebApp;
    readonly environment: keyof typeof WebApp.environments;
    readonly port: number;
    readonly bundle: string;
    readonly runtime?: ContainerRuntime;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MOUNT = '/data';
const ARCH_MAP = { amd64: 'x64', arm64: 'arm64' } as const;
const HEALTHCHECK_TIMEOUT_MS = 3000;

// --- [COMPOSITION] ---------------------------------------------------------------------

const planContainer = Effect.fn('planContainer')(function* ({ app, environment, port, bundle, runtime }: PlanContainerOptions) {
    const { protect } = WebApp.environments[environment];
    const bucketEntries = Record.filter(app.env, WebApp.Binding.$is('Bucket'));
    yield* Effect.forEach(Record.toEntries(bucketEntries), ([variable, bucket]) => WebApp.validateBucket(variable, bucket), { discard: true });
    const variables = yield* Effect.all(
        Record.map(app.env, (binding, variable) =>
            WebApp.Binding.$match(binding, {
                Sqlite: () => Effect.succeedSome(join(MOUNT, variable, 'database.sqlite')),
                Bucket: () => Effect.succeedSome(app.resourceName(environment, variable)),
                Postgres: () => Effect.asSome(Config.Redacted(variable)),
                Kv: () => Effect.asSome(Config.Redacted(variable)),
                Secret: () => Effect.asSome(Config.Redacted(variable)),
                Text: ({ value }) => Effect.succeedSome(value),
                Json: () => Effect.succeedNone,
            }),
        ),
        { concurrency: 'unbounded' },
    );
    const volumes = Record.collect(Record.filter(app.env, WebApp.Binding.$is('Sqlite')), (variable) => ({
        name: app.resourceName(environment, variable),
        target: join(MOUNT, variable),
        protect,
    }));
    const version = runtime?.version ?? process.version;
    const releaseBase = runtime?.sourceBase ?? process.release.sourceUrl;
    if (releaseBase === undefined) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `Node release source URL unavailable for ${version}; pass runtime.sourceBase`)();
    }
    const release = `node-${version}-linux`;
    const archives = Record.collect(ARCH_MAP, (platform, arch) => {
        const checksum = runtime?.checksums?.[arch];
        const flag = checksum === undefined ? '--unpack=true' : `--checksum=${checksum} --unpack=true`;
        return `FROM scratch AS ${platform}\nADD ${flag} ${new URL(`${release}-${arch}.tar.xz`, releaseBase).href} /\n`;
    }).join('');
    const readinessStatus = HttpStatus.fromLiteral('NoContent');
    const readinessCommand = [
        'CMD',
        'node',
        '--input-type=module',
        '--eval',
        `const response = await fetch('http://127.0.0.1:${port}${WebApp.probes.readiness}', { signal: AbortSignal.timeout(${HEALTHCHECK_TIMEOUT_MS}) }); if (response.status !== ${readinessStatus}) throw new Error('HTTP ' + response.status);`,
    ] as const;
    return {
        image: {
            dockerfile: [
                '# syntax=docker/dockerfile:1',
                archives.trimEnd(),
                'FROM ${TARGETARCH} AS release',
                'FROM debian:trixie-slim',
                `LABEL org.opencontainers.image.title="${app.name}" org.opencontainers.image.description="Hosted Node container for ${app.name}"`,
                `RUN apt-get update && apt-get install --yes --no-install-recommends libatomic1 && rm -rf /var/lib/apt/lists/* && useradd --uid 1000 --user-group node && install -d -o node -g node ${[MOUNT, ...volumes.map(({ target }) => target)].join(' ')}`,
                `COPY --from=release /${release}-*/bin/node /usr/local/bin/`,
                'WORKDIR /app',
                'COPY . .',
                'ENV NODE_ENV=production',
                `EXPOSE ${port}`,
                'STOPSIGNAL SIGTERM',
                'USER node',
                'ENTRYPOINT ["node", "--enable-source-maps"]',
                `CMD ["${WebApp.bundle.entry}.js"]`,
                '',
            ].join('\n'),
            context: { location: bundle },
        },
        readiness: {
            path: WebApp.probes.readiness,
            livenessPath: WebApp.probes.liveness,
            port,
            expectedStatus: readinessStatus,
            command: readinessCommand,
        },
        env: {
            ...Record.getSomes<string, string | Redacted.Redacted>(variables),
            PORT: `${port}`,
            [WebApp.environmentVariable]: environment,
        },
        volumes,
        buckets: Record.mapEntries(bucketEntries, ({ abortMultipartUpload, expire = {}, infrequentAccess = {}, cors = [] }, variable) => [app.resourceName(environment, variable), { protect, abortMultipartUpload, expire: expire[environment] ?? {}, infrequentAccess, cors }]),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { planContainer };
