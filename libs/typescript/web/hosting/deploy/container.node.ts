import { createRequire } from 'node:module';
import { join } from 'node:path/posix';
import process from 'node:process';
import { Config, Duration, Effect, Match, Predicate, Record, Result, Schema, SemVer, String } from 'effect';
import { HttpStatus } from 'effect/http';
import { App } from '#/app';
import { HostingError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const require = createRequire(import.meta.url);
const MOUNT = '/data';
const ARCH_MAP = { amd64: 'x64', arm64: 'arm64' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodePort = Schema.decodeEffect(Schema.Port.check(Schema.isGreaterThan(0)));
const decodeChecksum = Schema.decodeEffect(Schema.String.check(Schema.isPattern(/^sha256:[0-9a-f]{64}$/u)));
const decodeVersion = Schema.decodeEffect(Schema.SemVerFromString);
const decodeUrl = Schema.decodeEffect(Schema.URLFromString);
const image = Schema.decodeUnknownSync(Schema.Struct({ nx: Schema.Struct({ metadata: Schema.Struct({ docker: Schema.Struct({ images: Schema.Struct({ debian: Schema.NonEmptyString }) }) }) }) }))(require('#/package.json')).nx.metadata.docker.images.debian;

// --- [COMPOSITION] ---------------------------------------------------------------------

const planContainer = Effect.fn('planContainer')(function* ({
    app,
    environment,
    port,
    bundle,
    runtime,
}: {
    readonly app: App;
    readonly environment: keyof typeof App.environments;
    readonly port: number;
    readonly bundle: string;
    readonly runtime?: {
        readonly version?: string;
        readonly sourceBase?: string;
        readonly checksums?: Readonly<Record<(typeof ARCH_MAP)[keyof typeof ARCH_MAP], `sha256:${string}`>>;
    };
}) {
    yield* decodePort(port).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, 'port')));
    yield* Record.has(app.env, 'PORT') ? HostingError.of({ _tag: 'Invalid' }, 'PORT') : Effect.void;
    const parsedVersion = yield* decodeVersion(String.replace(/^v/u, '')(runtime?.version ?? process.version)).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, 'runtime.version')));
    const version = `v${SemVer.format(parsedVersion)}`;
    yield* Effect.forEach(runtime?.checksums === undefined ? [] : Record.toEntries(runtime.checksums), ([arch, checksum]) => decodeChecksum(checksum).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, `runtime.checksums.${arch}`))), { discard: true });
    const releaseBase =
        runtime?.sourceBase === undefined
            ? new URL((version === process.version ? process.release.sourceUrl : undefined) ?? `https://nodejs.org/download/release/${version}/`)
            : yield* decodeUrl(runtime.sourceBase).pipe(
                  Effect.mapBoth({
                      onSuccess: (url) => (url.pathname.endsWith('/') ? url : new URL(`${url.pathname}/${url.search}${url.hash}`, url)),
                      onFailure: HostingError.from({ _tag: 'Invalid' }, 'runtime.sourceBase'),
                  }),
              );
    const { protect } = App.environments[environment];
    const bucketEntries = Record.filter(app.env, App.Binding.$is('Bucket'));
    const sqliteEntries = Record.filter(app.env, Predicate.or(App.Binding.$is('Sqlite'), App.Binding.$is('Queue')));
    const secretVariables = yield* Effect.all(
        Record.filterMap(app.env, (binding, variable) =>
            Match.value(binding).pipe(
                Match.tag('Postgres', 'Secret', 'Webhook', () => Result.succeed(Config.Redacted(variable))),
                Match.tag('Kv', 'Workflow', 'DurableObject', () => HostingError.of({ _tag: 'Unsupported', fields: [binding._tag] }, `${app.name}.${variable}`).pipe(Result.succeed)),
                Match.when({ _tag: 'Bucket', infrequentAccess: (ages) => !Record.isEmptyRecord(ages) }, () => HostingError.of({ _tag: 'Unsupported', fields: ['infrequentAccess'] }, `${app.name}.${variable}`).pipe(Result.succeed)),
                Match.orElse(() => Result.failVoid),
            ),
        ),
        { concurrency: 'unbounded' },
    );
    const volumes = Record.collect(sqliteEntries, (variable) => ({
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
                `FROM ${image}`,
                'RUN apt-get update && apt-get install --yes --no-install-recommends libatomic1 && rm -rf /var/lib/apt/lists/* && useradd --uid 1000 --user-group node',
                `RUN install -d -o node -g node ${[MOUNT, ...volumes.map(({ target }) => target)].join(' ')}`,
                `COPY --from=release /${release}-*/bin/node /usr/local/bin/`,
                'WORKDIR /app',
                'COPY --chown=node:node . .',
                'ENV NODE_ENV=production',
                `EXPOSE ${port}`,
                'STOPSIGNAL SIGTERM',
                'USER node',
                'ENTRYPOINT ["node"]',
                `CMD ["${App.bundle.entry}.js"]`,
                '',
            ].join('\n'),
            context: { location: bundle },
        },
        readiness: {
            path: App.probes.readiness,
            command: [
                'CMD',
                'node',
                '--input-type=module',
                '--eval',
                `const response = await fetch('http://127.0.0.1:${port}${App.probes.readiness}', { signal: AbortSignal.timeout(${Duration.toMillis(Duration.seconds(3))}) }); if (response.status !== ${HttpStatus.fromLiteral('NoContent')}) throw new Error('HTTP ' + response.status);`,
            ] as const,
        },
        env: {
            ...Record.map(sqliteEntries, (_, variable) => join(MOUNT, variable, 'database.sqlite')),
            ...Record.map(bucketEntries, (_, variable) => app.resourceName(environment, variable)),
            ...secretVariables,
            PORT: `${port}`,
            [App.environmentVariable]: environment,
        },
        volumes,
        buckets: Record.mapEntries(bucketEntries, ({ abortMultipartUpload, expire = {}, cors = [] }, variable) => [app.resourceName(environment, variable), { protect, abortMultipartUpload, expire: expire[environment] ?? {}, cors }]),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { planContainer };
