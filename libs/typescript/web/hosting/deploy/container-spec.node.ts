import { join } from 'node:path/posix';
import process from 'node:process';
import { Config, Effect, Formatter, Match, Record, Result, Schema, SemVer, String, Struct } from 'effect';
import { HttpStatus } from 'effect/http';
import { App } from '#/app';
import { HostingError } from '#/errors';
import manifest from '#/package.json' with { type: 'json' };
import { ReservedNames } from '#/reserved-names';

// --- [VALUES] --------------------------------------------------------------------------

const MOUNT = '/data';
const databaseFiles: ReadonlySet<App['env'][string]['_tag']> = new Set(['Sqlite', 'Kv', 'Queue', 'Workflow', 'DurableObject'] as const);
const ARCH_MAP = { amd64: 'x64', arm64: 'arm64' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePort = Schema.decodeEffect(Schema.Port.check(Schema.isGreaterThan(0)));
const decodeChecksum = Schema.decodeEffect(Schema.String.check(Schema.isPattern(/^sha256:[0-9a-f]{64}$/v)));
const decodeVersion = Schema.decodeEffect(Schema.SemVerFromString);
const decodeUrl = Schema.decodeEffect(Schema.URLFromString);

const containerSpec = Effect.fn('containerSpec')(function* ({
    app,
    environment,
    port = 8080,
    bundle,
    bucketScope,
    runtime,
}: {
    readonly app: App;
    readonly environment: keyof typeof App.environments;
    readonly port?: number;
    readonly bundle: string;
    readonly bucketScope?: string;
    readonly runtime?: { readonly version?: string; readonly releaseUrl?: string; readonly checksums?: Readonly<Record<(typeof ARCH_MAP)[keyof typeof ARCH_MAP], `sha256:${string}`>> };
}) {
    yield* decodePort(port).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, 'port')));
    yield* Record.has(app.env, 'PORT') ? HostingError.of({ _tag: 'Invalid' }, 'PORT') : Effect.void;
    const parsedVersion = yield* decodeVersion(String.replace(/^v/v, '')(runtime?.version ?? process.version)).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, 'runtime.version')));
    const version = `v${SemVer.format(parsedVersion)}`;
    yield* Effect.forEach(runtime?.checksums === undefined ? [] : Record.toEntries(runtime.checksums), ([arch, checksum]) => decodeChecksum(checksum).pipe(Effect.mapError(HostingError.from({ _tag: 'Invalid' }, `runtime.checksums.${arch}`))), { discard: true });
    const releaseUrl =
        runtime?.releaseUrl === undefined
            ? new URL((version === process.version ? process.release.sourceUrl : undefined) ?? `https://nodejs.org/download/release/${version}/`)
            : yield* decodeUrl(runtime.releaseUrl).pipe(Effect.mapBoth({ onSuccess: (url) => (url.pathname.endsWith('/') ? url : new URL(`${url.pathname}/${url.search}${url.hash}`, url)), onFailure: HostingError.from({ _tag: 'Invalid' }, 'runtime.releaseUrl') }));
    const { protect } = App.environments[environment];
    const bucketEntries = Record.filter(app.env, App.Binding.$is('Bucket'));
    const bucketNames = Record.map(bucketEntries, (_, variable) => app.bucketName(environment, variable, bucketScope));
    const secretVariables = yield* Effect.all(
        Record.filterMap(app.env, (binding, variable) =>
            Match.value(binding).pipe(
                Match.tag('Postgres', 'Secret', 'Webhook', () => Result.succeed(Config.Redacted(variable))),
                Match.tag('Images', () => HostingError.of({ _tag: 'Unsupported', fields: [binding._tag] }, `${app.name}.${variable}`).pipe(Result.succeed)),
                Match.when({ _tag: 'Bucket', notify: Match.defined }, () => HostingError.of({ _tag: 'Unsupported', fields: ['notify'] }, `${app.name}.${variable}`).pipe(Result.succeed)),
                Match.orElse(() => Result.failVoid),
            ),
        ),
        { concurrency: 'unbounded' },
    );
    const mounts = Record.map(
        Record.filter(app.env, ({ _tag }) => databaseFiles.has(_tag)),
        (_, variable) => ({ name: app.resourceName(environment, variable), target: join(MOUNT, variable), protect }),
    );
    const volumes = Record.values(mounts);
    const release = `node-${version}-linux`;
    const readiness = ['bash', '-c', `exec 3<>/dev/tcp/127.0.0.1/${port} && printf 'GET ${App.probes.readiness} HTTP/1.1\\r\\nHost: 127.0.0.1\\r\\nConnection: close\\r\\n\\r\\n' >&3 && read -r _ status _ <&3 && [[ $status == ${HttpStatus.fromLiteral('NoContent')} ]]`] as const;
    const archives = Record.toEntries(ARCH_MAP).flatMap(([platform, arch]) => {
        const checksum = runtime?.checksums?.[arch];
        const add = ['ADD', ...(checksum === undefined ? [] : [`--checksum=${checksum}`]), '--unpack=true', new URL(`${release}-${arch}.tar.xz`, releaseUrl).href, '/'].join(' ');
        return [`FROM scratch AS ${platform}`, add];
    });
    return {
        image: {
            dockerfile: [
                '# syntax=docker/dockerfile:1',
                ...archives,
                'FROM ${TARGETARCH} AS release',
                `FROM ${manifest.nx.metadata.docker.images.debian}`,
                'RUN apt-get update && apt-get install --yes --no-install-recommends libatomic1 && rm -rf /var/lib/apt/lists/* && useradd --uid 1000 --user-group node',
                `RUN install -d -o node -g node ${[MOUNT, ...volumes.map(Struct.get('target'))].join(' ')}`,
                `COPY --from=release /${release}-*/bin/node /usr/local/bin/`,
                'WORKDIR /app',
                `COPY --chown=node:node ${App.bundle.assets}* ${App.bundle.assets}/`,
                `COPY --chown=node:node --exclude=${App.bundle.assets} --exclude=**/*.map . .`,
                'ENV NODE_ENV=production',
                `EXPOSE ${port}`,
                'STOPSIGNAL SIGTERM',
                `HEALTHCHECK --start-period=1m --start-interval=1s --timeout=3s CMD ${Formatter.formatJson(readiness)}`,
                'USER node',
                'ENTRYPOINT ["node"]',
                `CMD ["${App.bundle.entry}.js"]`,
                '',
            ].join('\n'),
            context: { location: bundle },
        },
        readiness: { path: App.probes.readiness, command: ['CMD', ...readiness] as const },
        env: { ...Record.map(mounts, ({ target }) => join(target, 'database.sqlite')), ...bucketNames, ...secretVariables, PORT: `${port}`, [ReservedNames.variables.environment]: environment },
        volumes,
        buckets: Record.mapEntries(bucketEntries, (rules, variable) => [app.bucketName(environment, variable, bucketScope), { ...Struct.omit(rules, ['_tag', 'notify']), protect, expire: rules.expire?.[environment] ?? {} }]),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { containerSpec };
