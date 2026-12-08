import { hash } from 'node:crypto';
import { isIPv4 } from 'node:net';
import aws from '@pulumi/aws';
import { AccountToken, DnsRecord, getAccountApiTokenPermissionGroupsListOutput, getZoneOutput, R2Bucket, R2BucketLifecycle } from '@pulumi/cloudflare';
import { remote } from '@pulumi/command';
import { Container, type ContainerArgs, getRegistryImageOutput, Network, Provider, RemoteImage, Tag, type types, Volume } from '@pulumi/docker';
import dockerBuild from '@pulumi/docker-build';
import { ActionsVariable } from '@pulumi/github';
import minio from '@pulumi/minio';
import { all, type CustomResourceOptions, getProject, type Input, interpolate, jsonStringify, type Output, output, secret } from '@pulumi/pulumi';
import { getDeviceOutput } from '@pulumi/tailscale';
import { Secret } from '@pulumiverse/doppler';
import { containers } from '@rasm/testing/containers';
import { Session } from '@rasm/web-hosting/auth/session';
import type { planContainer } from '@rasm/web-hosting/node/container';
import { Array, Data, Duration, Effect, Function, Option, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import manifest from '#/package.json' with { type: 'json' };
import type { Repository } from '#/repository-stack';

// --- [TYPES] ---------------------------------------------------------------------------

type Role = Data.TaggedEnum<{
    Cache: { readonly name: string; readonly kept: Duration.Duration; readonly abort: Duration.Duration };
    Bucket: { readonly name: string; readonly kept: Duration.Duration; readonly abort: Duration.Duration };
    Runner: { readonly label: string };
    Apps: { readonly owner: string };
    History: { readonly name: string };
    NixCache: { readonly name: string; readonly kept: Duration.Duration; readonly repositories: readonly `${string}/${string}`[] };
}>;
interface Row {
    readonly address: string;
    readonly tags: readonly `tag:${string}`[];
    readonly roles: readonly Role[];
}
type Secrets<K extends keyof typeof Machine.secrets> = Readonly<Record<(typeof Machine.secrets)[K][number], string>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const entrypoints = { web: 80, websecure: 443 } as const;
const { images } = manifest.nx.metadata.docker;
const { assets } = manifest.nx.metadata.pulumi;
const r2Scopes = ['Workers R2 Storage Bucket Item Read', 'Workers R2 Storage Bucket Item Write'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const BucketScope = Schema.Struct({ id: Schema.NonEmptyString, name: Schema.Literals(r2Scopes) });
const BucketScopes = Schema.Array(BucketScope).check(Schema.isBetweenLength(r2Scopes.length, r2Scopes.length));
class Storage extends Schema.Opaque<Storage>()(Schema.Struct(Struct.Record(['server', 'within', 'origin', 'region', 'user', 'key'], Schema.NonEmptyString))) {}

// --- [SERVICES] ------------------------------------------------------------------------

class Machine extends Data.Class<{
    readonly name: string;
    readonly zone: string;
    readonly roles: readonly Role[];
    readonly provider: Provider;
    readonly builder: dockerBuild.Provider;
    readonly network: Input<string>;
    readonly remote: Option.Option<{ readonly zoneId: Input<string>; readonly target: Input<string> }>;
}> {
    // --- [FLEET]

    static readonly Role = Data.taggedEnum<Role>();
    static readonly hosts = {
        'lucky.parametric-arsenal.cloud': {
            address: '31.97.131.41',
            tags: ['tag:server'],
            roles: [
                { _tag: 'History', name: 'atuin' },
                { _tag: 'NixCache', name: 'nix-cache', kept: Duration.days(30), repositories: ['bsamiee/Parametric_Forge'] },
            ],
        },
        'derby.parametric-arsenal.cloud': {
            address: '45.90.223.193',
            tags: ['tag:server'],
            roles: [
                { _tag: 'Cache', name: 'nx-cache', kept: Duration.days(30), abort: Duration.days(1) },
                { _tag: 'Bucket', name: 'cargo', kept: Duration.days(14), abort: Duration.days(1) },
                { _tag: 'Runner', label: 'unreal' },
            ],
        },
    } as const satisfies Record.ReadonlyRecord<string, Row>;
    static readonly local = { host: 'local.rasm.localhost', owner: 'owner@rasm.localhost' } as const;
    static readonly Storage = Storage;

    // --- [CONSTRUCTION]

    static readonly on = (host: string, { network, hub, running = [] }: { readonly network?: Input<string>; readonly hub?: Readonly<Record<'DOCKERHUB_USERNAME' | 'DOCKERHUB_TOKEN', string>> | undefined; readonly running?: readonly types.input.ProviderRegistryAuth[] } = {}) => {
        const [name, ...labels] = String.split(host, '.');
        const [zone, row] = [labels.join('.'), Record.get<string, Row>(Machine.hosts, host)];
        const roles = Option.match(row, { onNone: () => [Machine.Role.Apps({ owner: Machine.local.owner })], onSome: Struct.get('roles') });
        const dialed = Option.isSome(row) ? { host: `ssh://root@${name}` } : undefined;
        const pulling = UndefinedOr.map(hub, (rows) => [{ address: 'registry-1.docker.io', username: rows.DOCKERHUB_USERNAME, password: rows.DOCKERHUB_TOKEN }, ...(roles.some(Machine.Role.$is('Runner')) ? running : [])]);
        const provider = new Provider(host, { ...dialed, registryAuth: pulling });
        const located = Option.map(row, ({ address }) => [address, getZoneOutput({ filter: { name: zone } }).zoneId] as const).pipe(
            Option.map(([address, zoneId]) => ({ zoneId, target: network === undefined ? new DnsRecord(host, { zoneId, name: host, type: 'A', content: address, ttl: 1, proxied: false }).name : host })),
        );
        return new Machine({ name, zone, roles, provider, builder: new dockerBuild.Provider(host, { ...dialed }), network: network ?? new Network(host, { name: getProject() }, { provider }).name, remote: located });
    };

    // --- [ROUTING]

    static readonly entrypoint = 'websecure' satisfies keyof typeof entrypoints;
    static readonly guard = 'auth';
    static readonly base = /^(?<lead>FROM\s+(?:--\S+\s+)*)(?<named>[^\s@$]+)(?=\s|$)/gmu;
    static readonly forwarded = { id: 'Remote-User', email: 'Remote-Email' } as const;

    routed(service: string, port: number, extra: Readonly<Record<string, string>> = {}) {
        const address = `${service}.${this.zone}`;
        const stated = { 'traefik.enable': 'true', [`traefik.http.routers.${service}.rule`]: `Host(\`${address}\`)`, [`traefik.http.routers.${service}.entrypoints`]: Machine.entrypoint, [`traefik.http.services.${service}.loadbalancer.server.port`]: `${port}`, ...extra };
        const named = Option.toArray(this.remote).map(({ zoneId, target }) => new DnsRecord(address, { zoneId, name: address, type: 'CNAME', content: target, ttl: 1, proxied: false }));
        return { address, named, labels: Record.collect(stated, (label, value) => ({ label, value })) };
    }

    // --- [CONTAINERS]

    digested(image: string) {
        return interpolate`${image}@${getRegistryImageOutput({ name: image }, { provider: this.provider }).sha256Digest}`;
    }

    pulled(image: string, { digest, ...options }: CustomResourceOptions & { readonly digest?: Input<string> } = {}) {
        return new RemoteImage(`${this.name}-${image}`, { name: digest === undefined ? this.digested(image) : interpolate`${image}@${digest}` }, { provider: this.provider, ...options }).repoDigest;
    }

    tagged(image: string, options: CustomResourceOptions & { readonly digest?: Input<string> } = {}) {
        return new Tag(`${this.name}-${image}`, { sourceImage: this.pulled(image, options), targetImage: image }, { provider: this.provider }).targetImage;
    }

    imaged(image: string, inline: Input<string>, { cache, ...args }: Pick<dockerBuild.ImageArgs, 'context' | 'labels' | 'registries'> & { readonly cache?: string } = {}) {
        const stored = cache === undefined ? { load: true } : { exports: [{ registry: { annotations: args.labels } }], ...Struct.Record(['cacheFrom', 'cacheTo'], [{ registry: { ref: cache } }]) };
        const based = output(inline).apply((text) => {
            const stages = new Set(
                text
                    .matchAll(/^FROM\s.*\sAS\s+(?<stage>\S+)/gimu)
                    .map(({ groups }) => groups?.['stage'])
                    .filter(Predicate.isString),
            );
            const bases = new Set(
                text
                    .matchAll(Machine.base)
                    .map(({ groups }) => groups?.['named'])
                    .filter(Predicate.isString),
            ).difference(stages.union(new Set(['scratch'])));
            return all(Record.fromIterableWith(bases, (named) => [named, this.digested(named)])).apply((pinned) => text.replaceAll(Machine.base, (line: string, lead: string, named: string) => (named in pinned ? `${lead}${pinned[named]}` : line)));
        });
        return new dockerBuild.Image(`${this.name}-${image}`, { dockerfile: { inline: based }, context: { location: '-' }, tags: [image], push: false, buildOnPreview: false, ...stored, buildArgs: { BUILDKIT_DOCKERFILE_CHECK: 'error=true' }, ...args }, { provider: this.builder }).digest;
    }

    kept(volume: string, options: CustomResourceOptions = {}) {
        return new Volume(`${this.name}-${volume}`, { name: volume }, { provider: this.provider, ...options }).name;
    }

    contained(service: string, { tests, ...args }: Omit<ContainerArgs, 'name' | 'networksAdvanced' | 'restart' | 'logDriver' | 'logOpts' | 'wait' | 'healthcheck'> & { readonly tests?: readonly string[] }, options: CustomResourceOptions = {}) {
        return new Container(
            `${this.name}-${service}`,
            {
                name: service,
                networksAdvanced: [{ name: this.network }],
                restart: 'unless-stopped',
                logDriver: 'journald',
                logOpts: { tag: '{{.Name}}' },
                wait: true,
                waitTimeout: 300,
                destroyGraceSeconds: 120,
                ...UndefinedOr.map(tests, (stated) => ({ healthcheck: { tests: [...stated], interval: '10s' } })),
                ...args,
                envs: output(args.envs).apply((envs) => Array.prepend(envs ?? [], 'NO_COLOR=1')),
            },
            { provider: this.provider, ...options },
        );
    }

    // --- [PROVISIONING]

    static readonly #device = Function.memoize((machine: Machine) => getDeviceOutput({ hostname: machine.name }));
    static readonly #proxy = Function.memoize((machine: Machine) => {
        const secure = Machine.entrypoint.toUpperCase();
        return machine.contained('traefik', {
            tests: ['CMD', 'traefik', 'healthcheck'],
            image: machine.pulled(images.traefik),
            envs: [
                ...Record.collect(entrypoints, (name, port) => `TRAEFIK_ENTRYPOINTS_${name.toUpperCase()}_ADDRESS=:${port}`),
                `TRAEFIK_ENTRYPOINTS_WEB_HTTP_REDIRECTIONS_ENTRYPOINT_TO=${Machine.entrypoint}`,
                `TRAEFIK_ENTRYPOINTS_${secure}_HTTP_TLS=true`,
                `TRAEFIK_ENTRYPOINTS_${secure}_TRANSPORT_RESPONDINGTIMEOUTS_READTIMEOUT=30m`,
                'TRAEFIK_LOG_NOCOLOR=true',
                'TRAEFIK_PING=true',
                'TRAEFIK_PROVIDERS_DOCKER=true',
                'TRAEFIK_PROVIDERS_DOCKER_EXPOSEDBYDEFAULT=false',
                ...Option.match(machine.remote, {
                    onNone: () => [],
                    onSome: () => ['TRAEFIK_CERTIFICATESRESOLVERS_ACME_ACME_STORAGE=/var/lib/traefik/acme.json', 'TRAEFIK_CERTIFICATESRESOLVERS_ACME_ACME_TLSCHALLENGE=true', `TRAEFIK_ENTRYPOINTS_${secure}_HTTP_TLS_CERTRESOLVER=acme`, `TRAEFIK_ENTRYPOINTS_${secure}_HTTP3=true`],
                }),
            ],
            ports: [
                ...Record.values(entrypoints).map((port) => ({ internal: port, external: port })),
                ...Option.match(machine.remote, {
                    onNone: () => [],
                    onSome: () => [{ internal: entrypoints[Machine.entrypoint], external: entrypoints[Machine.entrypoint], protocol: 'udp' }],
                }),
            ],
            mounts: [
                { type: 'bind', source: '/var/run', target: '/var/run', readOnly: true },
                { type: 'volume', source: machine.kept('traefik'), target: '/var/lib/traefik' },
            ],
        });
    });
    static readonly #storages = new WeakMap<Machine, Output<Storage>>();
    static readonly #stored = (machine: Machine, rows: Secrets<'installed'>) =>
        Machine.#storages.getOrInsertComputed(machine, () => {
            const [user, key] = [secret(rows.RUSTFS_ACCESS_KEY), secret(rows.RUSTFS_SECRET_KEY)];
            const ports = { internal: 9000, external: 7412, health: '/health/ready' } as const;
            const published = Option.match(machine.remote, {
                onNone: () => ({ ips: output(['127.0.0.1']), address: '127.0.0.1' }),
                onSome: () => ({ ips: Machine.#device(machine).addresses.apply(Array.filter(isIPv4)), address: machine.name }),
            });
            const { address, named, labels } = machine.routed('storage', ports.internal);
            const serving = machine.contained(
                'storage',
                {
                    tests: ['CMD', 'curl', '--fail', '--silent', `http://127.0.0.1:${ports.internal}${ports.health}`],
                    image: machine.pulled(containers.rustfs),
                    envs: [interpolate`RUSTFS_ACCESS_KEY=${user}`, interpolate`RUSTFS_SECRET_KEY=${key}`, 'RUSTFS_CONSOLE_ENABLE=false', 'RUSTFS_OBS_LOG_DIRECTORY='],
                    ports: published.ips.apply(Array.map((ip) => ({ internal: ports.internal, external: ports.external, ip }))),
                    ulimits: [{ name: 'nofile', soft: 1_048_576, hard: 1_048_576 }],
                    mounts: [{ type: 'volume', source: machine.kept('storage'), target: '/data' }],
                    labels,
                },
                { dependsOn: [Machine.#proxy(machine), ...named] },
            );
            return output({ server: serving.urn.apply(() => `${published.address}:${ports.external}`), within: `http://storage:${ports.internal}`, origin: `https://${address}`, region: 'us-east-1', user, key } satisfies Record<keyof typeof Storage.fields, Input<string>>);
        });
    static readonly #hosted = (machine: Machine, { owner }: Data.TaggedEnum.Args<Role, 'Apps'>, rows: Secrets<'installed'>) => {
        const storage = Machine.#stored(machine, rows);
        const { guard, forwarded } = Machine;
        const port = 9091;
        const { address, named, labels } = machine.routed(guard, port, {
            [`traefik.http.middlewares.${guard}-check.forwardauth.address`]: `http://${guard}:${port}/api/authz/forward-auth`,
            [`traefik.http.middlewares.${guard}-check.forwardauth.authResponseHeaders`]: Record.values(forwarded).join(','),
            ...Record.mapEntries(forwarded, (header) => [`traefik.http.middlewares.${guard}-strip.headers.customrequestheaders.${header}`, '']),
            [`traefik.http.middlewares.${guard}.chain.middlewares`]: `${guard}-strip,${guard}-check`,
        });
        const configuration = {
            access_control: { default_policy: 'bypass', rules: [{ domain: `*.${machine.zone}`, resources: [`^${RegExp.escape(Session.paths.signIn)}([?].*)?$`], policy: 'one_factor' }] },
            authentication_backend: { file: { path: '/config/users.yml' }, password_reset: { disable: true } },
            notifier: { filesystem: { filename: '/var/lib/authelia/notification.txt' } },
            ntp: { disable_startup_check: true },
            session: { cookies: [{ domain: machine.zone, authelia_url: `https://${address}` }] },
            storage: { local: { path: '/var/lib/authelia/db.sqlite3' } },
        };
        machine.contained(
            guard,
            {
                image: machine.pulled(images.authelia),
                envs: Array.map(['AUTHELIA_SESSION_SECRET', 'AUTHELIA_STORAGE_ENCRYPTION_KEY'] as const, (row) => interpolate`${row}=${secret(rows[row])}`),
                uploads: [
                    { file: '/config/configuration.yml', content: jsonStringify(configuration) },
                    { file: '/config/users.yml', content: jsonStringify({ users: { owner: { displayname: 'Owner', email: owner, password: secret(rows.AUTHELIA_OWNER_PASSWORD_HASH) } } }) },
                ],
                mounts: [{ type: 'volume', source: machine.kept(guard), target: '/var/lib/authelia' }],
                labels,
            },
            { dependsOn: [Machine.#proxy(machine), ...named] },
        );
        return { network: output(machine.network), storage };
    };

    static readonly bucketed = (name: string, storage: Output<Storage>, buckets: Effect.Success<ReturnType<typeof planContainer>>['buckets']) => {
        const provider = new minio.Provider(name, { minioServer: storage.server, minioUser: storage.user, minioPassword: storage.key });
        const shared = Record.map(buckets, ({ cors }) => cors.map(({ origins, methods, headers, exposeHeaders, maxAge }) => ({ allowedOrigins: [...origins], allowedMethods: [...methods], allowedHeaders: [...headers], exposeHeaders: [...exposeHeaders], maxAgeSeconds: Duration.toSeconds(maxAge) })));
        const allowed = Record.filter(shared, Array.isArrayNonEmpty);
        const s3 = Option.map(
            Option.liftPredicate(allowed, Predicate.not(Record.isEmptyRecord)),
            () =>
                new aws.Provider(name, {
                    region: storage.region,
                    accessKey: storage.user,
                    secretKey: storage.key,
                    endpoints: [{ s3: interpolate`http://${storage.server}` }],
                    s3UsePathStyle: true,
                    ...Struct.Record(['skipCredentialsValidation', 'skipMetadataApiCheck', 'skipRegionValidation', 'skipRequestingAccountId'], true),
                }),
        );
        const created = Record.collect(buckets, (bucket, { protect, abortMultipartUpload, expire }) => {
            const made = new minio.S3Bucket(bucket, { bucket, forceDestroy: !protect }, { provider, protect });
            const rules = [
                { id: 'abort', abortIncompleteMultipartUpload: { daysAfterInitiation: Math.ceil(Duration.toDays(abortMultipartUpload)) } },
                ...Record.collect(expire, (prefix, age) => ({ id: `expire ${prefix}*`, ...(prefix === '' ? {} : { filter: { prefix } }), expiration: { days: Math.ceil(Duration.toDays(age)) } })),
            ];
            const cors = Option.zipWith(s3, Record.get(allowed, bucket), (s3Provider, corsRules) => new aws.s3.BucketCorsConfiguration(bucket, { bucket: made.bucket, corsRules }, { provider: s3Provider })).pipe(Option.toArray);
            return { arn: made.arn, configured: [new minio.S3BucketLifecycle(bucket, { bucket: made.bucket, rules }, { provider }), ...cors].map(({ id }) => id) };
        });
        const account = new minio.IamServiceAccount(name, { targetUser: storage.user, policy: jsonStringify({ Version: '2012-10-17', Statement: [{ Effect: 'Allow', Action: ['s3:*'], Resource: created.flatMap(({ arn }) => [arn, interpolate`${arn}/*`]) }] }) }, { provider });
        return { AWS_ENDPOINT_URL_S3: storage.within, AWS_REGION: storage.region, AWS_ACCESS_KEY_ID: all([account.accessKey, all(created.flatMap(({ configured }) => configured))]).apply(([id]) => id), AWS_SECRET_ACCESS_KEY: account.secretKey };
    };

    // --- [STACKS]

    static readonly secrets = {
        installed: ['AUTHELIA_OWNER_PASSWORD_HASH', 'AUTHELIA_SESSION_SECRET', 'AUTHELIA_STORAGE_ENCRYPTION_KEY', 'DOCKERHUB_TOKEN', 'DOCKERHUB_USERNAME', 'RUSTFS_ACCESS_KEY', 'RUSTFS_SECRET_KEY'],
        provisioned: ['ATUIN_PASSWORD', 'CLOUDFLARE_ACCOUNT_ID', 'EPIC_GHCR_TOKEN', 'GITHUB_TOKEN', 'NIX_CACHE_API_TOKEN', 'NIX_CACHE_DB_PASSWORD', 'NIX_CACHE_SIGNING_KEY', 'NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN', 'NX_SELF_HOSTED_REMOTE_CACHE_READ_TOKEN'],
    } as const;
    static readonly installed = (rows: Secrets<'installed'>) => Effect.sync(() => Machine.#hosted(Machine.on(Machine.local.host, { hub: rows }), Machine.local, rows));

    static readonly provisioned = (host: keyof typeof Machine.hosts, repository: Repository, rows: Secrets<keyof typeof Machine.secrets>) =>
        Effect.sync(() => {
            const machine = Machine.on(host, { hub: rows, running: [{ address: 'ghcr.io', username: repository.owner, password: rows.EPIC_GHCR_TOKEN }] });
            const served = machine.roles.map(
                Machine.Role.$match({
                    Cache: ({ name, kept, abort }): Readonly<Record<string, unknown>> => {
                        const { port, health } = { port: 3000, health: '/health' };
                        const scoped = Machine.bucketed(name, Machine.#stored(machine, rows), { [name]: { protect: false, abortMultipartUpload: abort, expire: { '': kept }, cors: [] } });
                        const { address, named, labels } = machine.routed(name, port, { [`traefik.http.services.${name}.loadbalancer.healthcheck.path`]: health });
                        const image = machine.imaged(
                            name,
                            `# syntax=docker/dockerfile:1
FROM scratch AS amd64
ADD --checksum=${assets['nx-cache-aws-amd64'].digest} --chmod=755 ${assets['nx-cache-aws-amd64'].url} /nx-cache-aws
FROM scratch AS arm64
ADD --checksum=${assets['nx-cache-aws-arm64'].digest} --chmod=755 ${assets['nx-cache-aws-arm64'].url} /nx-cache-aws
FROM \${TARGETARCH}
FROM gcr.io/distroless/cc-debian13:debug-nonroot
COPY --from=2 /nx-cache-aws /
ENTRYPOINT ["/nx-cache-aws"]
`,
                        );
                        const envs = Record.collect(
                            { S3_BUCKET_NAME: name, S3_ENDPOINT_URL: scoped.AWS_ENDPOINT_URL_S3, ...scoped, SERVICE_ACCESS_TOKEN: secret(rows.NX_SELF_HOSTED_REMOTE_CACHE_ACCESS_TOKEN), READ_ONLY_ACCESS_TOKEN: secret(rows.NX_SELF_HOSTED_REMOTE_CACHE_READ_TOKEN) },
                            (variable, value) => interpolate`${variable}=${value}`,
                        );
                        const serving = machine.contained(name, { tests: ['CMD', '/busybox/wget', '--quiet', '--spider', `http://127.0.0.1:${port}${health}`], image, init: true, envs, labels }, { dependsOn: [Machine.#proxy(machine), ...named] });
                        return { [name]: serving.urn.apply(() => `https://${address}`) };
                    },
                    Bucket: ({ name, kept, abort }) => {
                        const storage = Machine.#stored(machine, rows);
                        const { AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY } = Machine.bucketed(name, storage, { [name]: { protect: false, abortMultipartUpload: abort, expire: { '': kept }, cors: [] } });
                        const variables = Record.map(
                            { RUNS_ON_S3_BUCKET_CACHE: name, RUNS_ON_S3_BUCKET_ENDPOINT: storage.origin, RUNS_ON_S3_FORCE_PATH_STYLE: 'true', AWS_REGION: storage.region },
                            (value, row) => new ActionsVariable(`${name}-${row}`, { repository: repository.name, variableName: row, value }).variableName,
                        );
                        const secrets = Record.map({ AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY }, (value, row) => new Secret(`${name}-${row}`, { project: repository.project, config: 'ci' satisfies (typeof Repository.configs)[number], name: row, value }).name);
                        return { [name]: { ...variables, ...secrets } };
                    },
                    Apps: (settings) => Machine.#hosted(machine, settings, rows),
                    History: ({ name }) => {
                        const { owner } = repository;
                        const [port, file] = [8888, '/run/password'];
                        const { address, named, labels } = machine.routed(name, port);
                        const serving = machine.contained(
                            name,
                            {
                                image: machine.pulled(images.atuin),
                                entrypoints: ['/bin/sh', '-c'],
                                command: [`(atuin-server admin user create --email "${owner}@users.noreply.github.com" "${owner}" < ${file} || atuin-server admin user set-password "${owner}" < ${file}) && exec atuin-server start`],
                                envs: ['ATUIN_HOST=0.0.0.0', `ATUIN_PORT=${port}`, 'ATUIN_DB_URI=sqlite:///config/atuin.db', 'RUST_LOG=warn,atuin_server=info'],
                                uploads: [{ file, content: interpolate`${secret(rows.ATUIN_PASSWORD)}\n` }],
                                mounts: [{ type: 'volume', source: machine.kept('atuin', { protect: true }), target: '/config' }],
                                labels,
                            },
                            { dependsOn: [Machine.#proxy(machine), ...named] },
                        );
                        return { [name]: serving.urn.apply(() => `https://${address}`) };
                    },
                    NixCache: ({ name, kept, repositories }) => {
                        const accountId = rows.CLOUDFLARE_ACCOUNT_ID;
                        const secrets = Record.map(Struct.pick(rows, ['NIX_CACHE_API_TOKEN', 'NIX_CACHE_DB_PASSWORD', 'NIX_CACHE_SIGNING_KEY']), (value) => secret(value));
                        const [port, dbName, dbUser] = [5751, `${name}-db`, 'niks3'] as const;
                        const bucket = new R2Bucket(name, { accountId, name }, { protect: true });
                        const lifecycle = new R2BucketLifecycle(`${name}-lifecycle`, {
                            accountId,
                            bucketName: bucket.name,
                            rules: [
                                {
                                    id: 'abort-incomplete-multipart-uploads',
                                    enabled: true,
                                    conditions: { prefix: '' },
                                    abortMultipartUploadsTransition: { condition: { type: 'Age', maxAge: Duration.toSeconds(Duration.days(2)) } },
                                },
                            ],
                        });
                        const permissionGroups = getAccountApiTokenPermissionGroupsListOutput({ accountId, scope: 'com.cloudflare.edge.r2.bucket' }).results.apply((groups) =>
                            Schema.decodePromise(BucketScopes)(Array.dedupeWith(groups.filter(Schema.is(BucketScope)), (left, right) => left.name === right.name)).then(Array.map(({ id }) => ({ id }))),
                        );
                        const r2Token = new AccountToken(`${name}-r2`, {
                            accountId,
                            name: `${name} R2`,
                            policies: [{ effect: 'allow', permissionGroups, resources: jsonStringify(bucket.name.apply((bucketName) => ({ [`com.cloudflare.edge.r2.bucket.${accountId}_default_${bucketName}`]: '*' }))) }],
                        });
                        const database = machine.contained(dbName, {
                            tests: ['CMD-SHELL', `pg_isready -U ${dbUser} -d ${dbUser}`],
                            image: machine.pulled(images.postgres),
                            command: [
                                'postgres',
                                ...Record.collect(
                                    {
                                        shared_buffers: '256MB',
                                        work_mem: '16MB',
                                        maintenance_work_mem: '128MB',
                                        wal_buffers: '16MB',
                                        wal_compression: 'on',
                                        random_page_cost: '1.1',
                                        effective_io_concurrency: '200',
                                        io_max_workers: '4',
                                        autovacuum_vacuum_scale_factor: '0.05',
                                        autovacuum_analyze_scale_factor: '0.02',
                                        shared_preload_libraries: 'pg_stat_statements',
                                        log_min_duration_statement: '500',
                                    },
                                    (key, value) => ['-c', `${key}=${value}`],
                                ).flat(),
                            ],
                            envs: [`POSTGRES_USER=${dbUser}`, `POSTGRES_DB=${dbUser}`, interpolate`POSTGRES_PASSWORD=${secrets.NIX_CACHE_DB_PASSWORD}`],
                            mounts: [{ type: 'volume', source: machine.kept(dbName, { protect: true }), target: '/var/lib/postgresql' }],
                        });
                        const { address, named, labels } = machine.routed(name, port, {
                            [`traefik.http.routers.${name}.service`]: name,
                            [`traefik.http.routers.${name}-internal.rule`]: `Host(\`${name}.${machine.zone}\`) && (PathPrefix(\`/metrics\`) || PathPrefix(\`/api/cache-stats\`))`,
                            [`traefik.http.routers.${name}-internal.entrypoints`]: Machine.entrypoint,
                            [`traefik.http.routers.${name}-internal.middlewares`]: `${name}-tailnet`,
                            [`traefik.http.routers.${name}-internal.service`]: name,
                            [`traefik.http.middlewares.${name}-tailnet.ipallowlist.sourcerange`]: '100.64.0.0/10,fd7a:115c:a1e0::/48',
                        });
                        const oidc = {
                            providers: {
                                github: {
                                    issuer: 'https://token.actions.githubusercontent.com',
                                    audience: `https://${address}`,
                                    rules: [
                                        { bound_claims: { repository: [...repositories], ref: ['refs/heads/main', 'refs/heads/update/*'] }, scopes: ['read', 'write'] },
                                        { bound_claims: { repository: [...repositories], event_name: ['pull_request'] }, scopes: ['read'] },
                                    ],
                                },
                            },
                        };
                        const serving = machine.contained(
                            name,
                            {
                                tests: ['CMD', 'wget', '--quiet', '--spider', `http://127.0.0.1:${port}/readyz`],
                                image: machine.pulled(images.niks3),
                                envs: [
                                    'NIKS3_DB_FILE=/run/db-url',
                                    `NIKS3_HTTP_ADDR=:${port}`,
                                    `NIKS3_S3_ENDPOINT=${accountId}.r2.cloudflarestorage.com`,
                                    interpolate`NIKS3_S3_BUCKET=${bucket.name}`,
                                    'NIKS3_S3_REGION=auto',
                                    'NIKS3_S3_USE_SSL=true',
                                    'NIKS3_S3_ACCESS_KEY_PATH=/run/s3-access-key',
                                    'NIKS3_S3_SECRET_KEY_PATH=/run/s3-secret-key',
                                    'NIKS3_API_TOKEN_PATH=/run/api-token',
                                    'NIKS3_SIGN_KEY_PATHS=/run/signing-key',
                                    'NIKS3_OIDC_CONFIG=/run/oidc.json',
                                    `NIKS3_CACHE_URL=https://${address}`,
                                    'NIKS3_CACHE_PRIORITY=50',
                                    'NIKS3_ENABLE_READ_PROXY=true',
                                    'NIKS3_READ_REDIRECT_TTL=15m',
                                    'NIKS3_ABORT_INCOMPLETE_UPLOADS_DAYS=0',
                                ],
                                uploads: [
                                    { file: '/run/db-url', content: interpolate`postgres://${dbUser}:${secrets.NIX_CACHE_DB_PASSWORD}@${dbName}:5432/${dbUser}?sslmode=disable&pool_max_conns=20&pool_min_conns=2&pool_max_conn_idle_time=5m\n`, permissions: '0600' },
                                    { file: '/run/s3-access-key', content: interpolate`${r2Token.id}\n`, permissions: '0600' },
                                    { file: '/run/s3-secret-key', content: secret(r2Token.value.apply((raw) => `${hash('sha256', raw)}\n`)), permissions: '0600' },
                                    { file: '/run/api-token', content: interpolate`${secrets.NIX_CACHE_API_TOKEN}\n`, permissions: '0600' },
                                    { file: '/run/signing-key', content: interpolate`${secrets.NIX_CACHE_SIGNING_KEY}\n`, permissions: '0600' },
                                    { file: '/run/oidc.json', content: jsonStringify(oidc), permissions: '0644' },
                                ],
                                labels,
                            },
                            { dependsOn: [Machine.#proxy(machine), database, lifecycle, ...named] },
                        );
                        const [hours, unit] = [Math.ceil(Duration.toHours(kept)), `niks3-gc-${name}`] as const;
                        const gcRemoved = `systemctl disable --now ${unit}.timer 2>/dev/null || true; rm -f "/etc/systemd/system/${unit}.service" "/etc/systemd/system/${unit}.timer"; systemctl daemon-reload`;
                        const gcInstalled = [
                            'set -eu',
                            `install -m 644 /dev/stdin "/etc/systemd/system/${unit}.service" <<'EOF'`,
                            '[Unit]',
                            `Description=Garbage-collect ${name} binary cache closures older than ${hours}h`,
                            'Requires=docker.service',
                            'After=docker.service',
                            '[Service]',
                            'Type=oneshot',
                            `ExecStart=/usr/bin/docker exec ${name} /bin/niks3 gc --server-url http://127.0.0.1:${port} --auth-token-path /run/api-token --older-than=${hours}h`,
                            'EOF',
                            `install -m 644 /dev/stdin "/etc/systemd/system/${unit}.timer" <<'EOF'`,
                            '[Unit]',
                            `Description=Daily garbage collection for ${name} binary cache`,
                            '[Timer]',
                            'OnCalendar=*-*-* 03:00 UTC',
                            'RandomizedDelaySec=1800',
                            'Persistent=true',
                            '[Install]',
                            'WantedBy=timers.target',
                            'EOF',
                            'systemctl daemon-reload',
                            `systemctl enable ${unit}.timer`,
                            `systemctl restart ${unit}.timer`,
                        ].join('\n');
                        const gc = new remote.Command(
                            `${machine.name}-${unit}`,
                            { connection: { host: machine.name }, addPreviousOutputInEnv: false, logging: 'stderr', create: gcInstalled, update: gcInstalled, delete: gcRemoved, triggers: [hash('sha256', gcInstalled)] },
                            { dependsOn: [serving], deleteBeforeReplace: true },
                        );
                        return { [name]: all([serving.urn, gc.id]).apply(() => `https://${address}`) };
                    },
                    Runner: ({ label }) => {
                        const { runner } = repository;
                        const { url, digest } = assets['actions-runner'];
                        const drained = Duration.hours(2);
                        const [folder, tools, unit, archive] = [`/home/${runner}/actions-runner-${label}`, `/home/${runner}/actions-tools-${label}`, `actions.runner.${label}.service`, `/tmp/actions-runner-${label}.tar.gz`];
                        const removed = `systemctl disable --now ${unit}; rm -rf "/etc/systemd/system/${unit}" "${folder}"; systemctl daemon-reload`;
                        const register = `#!/bin/bash
set -euo pipefail
rm -rf "${folder}/_work"
curl -fsS -H "Authorization: Bearer $(cat "${folder}/.token")" -d '{"name":"${machine.name}-${label}-'"$(date +%s)"'","runner_group_id":1,"labels":["self-hosted","${label}"]}' https://api.github.com/repos/${repository.owner}/${repository.name}/actions/runners/generate-jitconfig | jq -r .encoded_jit_config | install -m 600 -o ${runner} -g ${runner} /dev/stdin "${folder}/.jit"`;
                        const installation = [
                            'token=$(cat)',
                            removed,
                            'set -eu',
                            `install -d -o ${runner} -g ${runner} "${folder}" "${tools}" && cd "${folder}"`,
                            `curl -fsSL -o "${archive}" ${url}`,
                            `test "sha256:$(sha256sum "${archive}" | cut -d " " -f 1)" = "${digest}"`,
                            `sudo -u ${runner} tar xzf "${archive}" && rm "${archive}"`,
                            './bin/installdependencies.sh',
                            `(umask 077 && printf '%s' "$token" > .token)`,
                            `install -m 700 /dev/stdin register <<'EOF'\n${register}\nEOF`,
                            `install -m 644 /dev/stdin "/etc/systemd/system/${unit}" <<'EOF'`,
                            '[Unit]',
                            `Description=GitHub Actions runner ${label}, registered for one job at a time`,
                            'After=docker.service network-online.target',
                            'Wants=network-online.target',
                            '[Service]',
                            `User=${runner}`,
                            `WorkingDirectory=${folder}`,
                            `Environment=RUNNER_TOOL_CACHE=${tools}`,
                            `ExecStartPre=+${folder}/register`,
                            `ExecStart=/bin/bash -c 'exec ./run.sh --jitconfig "$$(cat .jit)"'`,
                            `ExecStop=/bin/bash -c 'while pgrep -f "^${folder}/bin/Runner.Worker" >/dev/null; do sleep 10; done'`,
                            'Restart=always',
                            'RestartSec=5s',
                            `TimeoutStopSec=${Duration.toSeconds(drained)}s`,
                            '[Install]',
                            'WantedBy=multi-user.target',
                            'EOF',
                            'systemctl daemon-reload',
                            `systemctl enable --now ${unit}`,
                        ].join('\n');
                        const connection = { host: machine.name };
                        const kept = new remote.Command(`${machine.name}-tools-${label}`, { connection, delete: `rm -rf "${tools}"` });
                        const instance = new remote.Command(
                            `${machine.name}-runner-${label}`,
                            { connection, addPreviousOutputInEnv: false, logging: 'stderr', create: installation, delete: removed, stdin: secret(rows.GITHUB_TOKEN), triggers: [Machine.#device(machine).nodeId] },
                            { dependsOn: [kept], deleteBeforeReplace: true, customTimeouts: Struct.Record(['create', 'update', 'delete'], `${drained.pipe(Duration.sum(Duration.minutes(15)), Duration.toMinutes)}m`) },
                        );
                        return { [label]: instance.id, engines: Array.map(repository.engines, (version) => machine.tagged(`ghcr.io/epicgames/unreal-engine:dev-slim-${version}`, { customTimeouts: { create: '2h', update: '2h' } })) };
                    },
                }),
            );
            return Record.fromEntries(served.flatMap(Record.toEntries));
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Machine };
