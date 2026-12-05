import { join } from 'node:path/posix';
import process from 'node:process';
import { Array, Config, Duration, Effect, Record, Result, Schema, SemVer, String } from 'effect';
import { HttpStatus } from 'effect/http';
import { WebApp } from '#/app';
import { HostingError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MOUNT = '/data';
const ARCH_MAP = { amd64: 'x64', arm64: 'arm64' } as const;
const CHECKSUM = /^sha256:[0-9a-f]{64}$/u;
const RESERVED_VARS: ReadonlySet<string> = new Set(['PORT', WebApp.environmentVariable]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const planContainer = Effect.fn('planContainer')(function* ({
    app,
    environment,
    port,
    bundle,
    runtime,
}: {
    readonly app: WebApp;
    readonly environment: keyof typeof WebApp.environments;
    readonly port: number;
    readonly bundle: string;
    readonly runtime?: {
        readonly version?: string;
        readonly sourceBase?: string;
        readonly checksums?: Readonly<Record<(typeof ARCH_MAP)[keyof typeof ARCH_MAP], `sha256:${string}`>>;
    };
}) {
    if (!Schema.is(Schema.Port)(port) || port <= 0) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, 'port')();
    }
    const reserved = Record.keys(app.env).find((variable) => RESERVED_VARS.has(variable));
    if (reserved !== undefined) {
        return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, reserved)();
    }
    const parsedVersion = yield* Schema.decodeEffect(Schema.SemVerFromString)(String.replace(/^v/u, '')(runtime?.version ?? process.version)).pipe(Effect.mapError(HostingError.of({ _tag: 'InvalidConfiguration' }, 'runtime.version')));
    const version = `v${SemVer.format(parsedVersion)}`;
    if (runtime?.checksums !== undefined) {
        for (const [arch, checksum] of Record.toEntries(runtime.checksums)) {
            if (!CHECKSUM.test(checksum)) {
                return yield* HostingError.of({ _tag: 'InvalidConfiguration' }, `runtime.checksums.${arch}`)();
            }
        }
    }
    const releaseBase = yield* runtime?.sourceBase === undefined
        ? Effect.succeed(new URL(version === process.version && process.release.sourceUrl !== undefined ? process.release.sourceUrl : `https://nodejs.org/download/release/${version}/`))
        : Schema.decodeEffect(Schema.URLFromString)(runtime.sourceBase).pipe(
              Effect.mapBoth({
                  onSuccess: (url) => {
                      const normalized = new URL(url.href);
                      if (!normalized.pathname.endsWith('/')) {
                          normalized.pathname = `${normalized.pathname}/`;
                      }
                      return normalized;
                  },
                  onFailure: HostingError.of({ _tag: 'InvalidConfiguration' }, 'runtime.sourceBase'),
              }),
          );
    const { protect } = WebApp.environments[environment];
    const bucketEntries = Record.filter(app.env, WebApp.Binding.$is('Bucket'));
    const unsupportedInfrequent = Record.collect(bucketEntries, (variable, { infrequentAccess }) => (infrequentAccess !== undefined && !Record.isEmptyRecord(infrequentAccess) ? [`env.${variable}.infrequentAccess`] : [])).flat();
    if (Array.isArrayNonEmpty(unsupportedInfrequent)) {
        return yield* HostingError.of({ _tag: 'UnsupportedConfiguration', fields: unsupportedInfrequent }, app.name)();
    }
    const variables = yield* Effect.all(
        Record.filterMap(app.env, (binding, variable) =>
            WebApp.Binding.$match(binding, {
                Sqlite: () => Result.succeed(Effect.succeed(join(MOUNT, variable, 'database.sqlite'))),
                Bucket: () => Result.succeed(Effect.succeed(app.resourceName(environment, variable))),
                Postgres: () => Result.succeed(Config.Redacted(variable)),
                Kv: () => Result.succeed(HostingError.of({ _tag: 'UnsupportedBinding', variable, kind: 'Kv' }, app.name)()),
                Secret: () => Result.succeed(Config.Redacted(variable)),
                Text: () => Result.failVoid,
                Json: () => Result.failVoid,
            }),
        ),
        { concurrency: 'unbounded' },
    );
    const volumes = Record.collect(Record.filter(app.env, WebApp.Binding.$is('Sqlite')), (variable) => ({
        name: app.resourceName(environment, variable),
        target: join(MOUNT, variable),
        protect,
    }));
    const release = `node-${version}-linux`;
    const archives = Record.toEntries(ARCH_MAP).flatMap(([platform, arch]) => {
        const checksum = runtime?.checksums?.[arch];
        const add = ['ADD', ...(checksum === undefined ? [] : [`--checksum=${checksum}`]), '--unpack=true', new URL(`${release}-${arch}.tar.xz`, releaseBase).href, '/'].join(' ');
        return [`FROM scratch AS ${platform}`, add];
    });
    return {
        image: {
            dockerfile: [
                '# syntax=docker/dockerfile:1',
                ...archives,
                'FROM ${TARGETARCH} AS release',
                'FROM debian:trixie-slim',
                `LABEL org.opencontainers.image.title="${app.name}" org.opencontainers.image.description="Hosted Node container for ${app.name}"`,
                `RUN apt-get update && apt-get install --yes --no-install-recommends libatomic1 && rm -rf /var/lib/apt/lists/* && useradd --uid 1000 --user-group node && install -d -o node -g node ${[MOUNT, ...volumes.map(({ target }) => target)].join(' ')}`,
                `COPY --from=release /${release}-*/bin/node /usr/local/bin/`,
                'WORKDIR /app',
                'COPY --chown=node:node . .',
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
            command: [
                'CMD',
                'node',
                '--input-type=module',
                '--eval',
                `const response = await fetch('http://127.0.0.1:${port}${WebApp.probes.readiness}', { signal: AbortSignal.timeout(${Duration.toMillis(Duration.seconds(3))}) }); if (response.status !== ${HttpStatus.fromLiteral('NoContent')}) throw new Error('HTTP ' + response.status);`,
            ] as const,
        },
        env: {
            ...variables,
            PORT: `${port}`,
            [WebApp.environmentVariable]: environment,
        },
        volumes,
        buckets: Record.mapEntries(bucketEntries, ({ abortMultipartUpload, expire = {}, cors = [] }, variable) => [app.resourceName(environment, variable), { protect, abortMultipartUpload, expire: expire[environment] ?? {}, cors }]),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { planContainer };
