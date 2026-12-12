import aws from '@pulumi/aws';
import { Container, type ContainerArgs, getRegistryImageOutput, Network, Provider, RemoteImage, Volume } from '@pulumi/docker';
import dockerBuild from '@pulumi/docker-build';
import minio from '@pulumi/minio';
import { all, type CustomResourceOptions, getProject, type Input, interpolate, jsonStringify, type Output, output, secret } from '@pulumi/pulumi';
import { Session } from '@rasm/web-hosting/auth/session';
import type { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { Array, Data, Duration, Effect, Function, Option, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import manifest from '#/package.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type Secrets<K extends keyof typeof Machine.secrets> = Readonly<Record<(typeof Machine.secrets)[K][number], string>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENTRYPOINTS = { web: 80, websecure: 443 } as const;
const { images } = manifest.nx.metadata.docker;

// --- [MODELS] --------------------------------------------------------------------------

class Storage extends Schema.Opaque<Storage>()(Schema.Struct(Struct.Record(['server', 'within', 'origin', 'region', 'user', 'key'], Schema.NonEmptyString))) {}

// --- [SERVICES] ------------------------------------------------------------------------

class Machine extends Data.Class<{
    readonly name: string;
    readonly zone: string;
    readonly provider: Provider;
    readonly builder: dockerBuild.Provider;
    readonly network: Input<string>;
}> {
    // --- [FLEET]

    static readonly local = { host: 'local.rasm.localhost', owner: 'owner@rasm.localhost' } as const;
    static readonly Storage = Storage;

    // --- [CONSTRUCTION]

    static readonly on = (host: string, { network, hub }: { readonly network?: Input<string>; readonly hub?: Readonly<Record<'DOCKERHUB_USERNAME' | 'DOCKERHUB_TOKEN', string>> | undefined } = {}) => {
        const [name, ...labels] = String.split(host, '.');
        const zone = labels.join('.');
        const pulling = UndefinedOr.map(hub, (rows) => [{ address: 'registry-1.docker.io', username: rows.DOCKERHUB_USERNAME, password: rows.DOCKERHUB_TOKEN }]);
        const provider = new Provider(host, { registryAuth: pulling });
        return new Machine({ name, zone, provider, builder: new dockerBuild.Provider(host), network: network ?? new Network(host, { name: getProject() }, { provider }).name });
    };

    // --- [ROUTING]

    static readonly entrypoint = 'websecure' satisfies keyof typeof ENTRYPOINTS;
    static readonly guard = 'auth';
    static readonly base = /^(?<lead>FROM\s+(?:--\S+\s+)*)(?<named>[^\s@$]+)(?=\s|$)/gmu;
    static readonly forwarded = { id: 'Remote-User', email: 'Remote-Email' } as const;

    route(service: string, port: number, extra: Readonly<Record<string, string>> = {}) {
        const address = `${service}.${this.zone}`;
        const stated = { 'traefik.enable': 'true', [`traefik.http.routers.${service}.rule`]: `Host(\`${address}\`)`, [`traefik.http.routers.${service}.entrypoints`]: Machine.entrypoint, [`traefik.http.services.${service}.loadbalancer.server.port`]: `${port}`, ...extra };
        return { address, labels: Record.collect(stated, (label, value) => ({ label, value })) };
    }

    // --- [CONTAINERS]

    digest(image: string) {
        return interpolate`${image}@${getRegistryImageOutput({ name: image }, { provider: this.provider }).sha256Digest}`;
    }

    pull(image: string, { digest, ...options }: CustomResourceOptions & { readonly digest?: Input<string> } = {}) {
        return new RemoteImage(`${this.name}-${image}`, { name: digest === undefined ? this.digest(image) : interpolate`${image}@${digest}` }, { provider: this.provider, ...options }).repoDigest;
    }

    buildImage(image: string, inline: Input<string>, { cache, ...args }: Pick<dockerBuild.ImageArgs, 'context' | 'labels' | 'registries'> & { readonly cache?: string } = {}) {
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
            return all(Record.fromIterableWith(bases, (named) => [named, this.digest(named)])).apply((pinned) => text.replaceAll(Machine.base, (line: string, lead: string, named: string) => (named in pinned ? `${lead}${pinned[named]}` : line)));
        });
        return new dockerBuild.Image(`${this.name}-${image}`, { dockerfile: { inline: based }, context: { location: '-' }, tags: [image], push: false, buildOnPreview: false, ...stored, buildArgs: { BUILDKIT_DOCKERFILE_CHECK: 'error=true' }, ...args }, { provider: this.builder }).digest;
    }

    createVolume(volume: string, options: CustomResourceOptions = {}) {
        return new Volume(`${this.name}-${volume}`, { name: volume }, { provider: this.provider, ...options }).name;
    }

    runContainer(service: string, { tests, ...args }: Omit<ContainerArgs, 'name' | 'networksAdvanced' | 'restart' | 'logDriver' | 'logOpts' | 'wait' | 'healthcheck'> & { readonly tests?: readonly string[] }, options: CustomResourceOptions = {}) {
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

    static readonly #proxy = Function.memoize((machine: Machine) => {
        const secure = Machine.entrypoint.toUpperCase();
        return machine.runContainer('traefik', {
            tests: ['CMD', 'traefik', 'healthcheck'],
            image: machine.pull(images.traefik),
            envs: [
                ...Record.collect(ENTRYPOINTS, (name, port) => `TRAEFIK_ENTRYPOINTS_${name.toUpperCase()}_ADDRESS=:${port}`),
                `TRAEFIK_ENTRYPOINTS_WEB_HTTP_REDIRECTIONS_ENTRYPOINT_TO=${Machine.entrypoint}`,
                `TRAEFIK_ENTRYPOINTS_${secure}_HTTP_TLS=true`,
                `TRAEFIK_ENTRYPOINTS_${secure}_TRANSPORT_RESPONDINGTIMEOUTS_READTIMEOUT=30m`,
                'TRAEFIK_LOG_NOCOLOR=true',
                'TRAEFIK_PING=true',
                'TRAEFIK_PROVIDERS_DOCKER=true',
                'TRAEFIK_PROVIDERS_DOCKER_EXPOSEDBYDEFAULT=false',
            ],
            ports: Record.values(ENTRYPOINTS).map((port) => ({ internal: port, external: port })),
            mounts: [
                { type: 'bind', source: '/var/run', target: '/var/run', readOnly: true },
                { type: 'volume', source: machine.createVolume('traefik'), target: '/var/lib/traefik' },
            ],
        });
    });
    static readonly #storages = new WeakMap<Machine, Output<Storage>>();
    static readonly #createStorage = (machine: Machine, rows: Secrets<'installed'>) =>
        Machine.#storages.getOrInsertComputed(machine, () => {
            const user = secret(rows.RUSTFS_ACCESS_KEY);
            const key = secret(rows.RUSTFS_SECRET_KEY);
            const ports = { internal: 9000, external: 7412, health: '/health/ready' } as const;
            const hostIp = '127.0.0.1';
            const { address, labels } = machine.route('storage', ports.internal);
            const serving = machine.runContainer(
                'storage',
                {
                    tests: ['CMD', 'curl', '--fail', '--silent', `http://127.0.0.1:${ports.internal}${ports.health}`],
                    image: machine.pull(images.rustfs),
                    envs: [interpolate`RUSTFS_ACCESS_KEY=${user}`, interpolate`RUSTFS_SECRET_KEY=${key}`, 'RUSTFS_CONSOLE_ENABLE=false', 'RUSTFS_OBS_LOG_DIRECTORY='],
                    ports: [{ internal: ports.internal, external: ports.external, ip: hostIp }],
                    ulimits: [{ name: 'nofile', soft: 1_048_576, hard: 1_048_576 }],
                    mounts: [{ type: 'volume', source: machine.createVolume('storage'), target: '/data' }],
                    labels,
                },
                { dependsOn: [Machine.#proxy(machine)] },
            );
            return output({ server: serving.urn.apply(() => `${hostIp}:${ports.external}`), within: `http://storage:${ports.internal}`, origin: `https://${address}`, region: 'us-east-1', user, key } satisfies Record<keyof typeof Storage.fields, Input<string>>);
        });
    static readonly #office = (machine: Machine) => {
        const name = 'office';
        const port = 3000;
        const { address, labels } = machine.route(name, port);
        const serving = machine.runContainer(name, { tests: ['CMD', 'curl', '--fail', '--silent', `http://127.0.0.1:${port}/health`], image: machine.pull(images.gotenberg), labels }, { dependsOn: [Machine.#proxy(machine)] });
        return serving.urn.apply(() => `https://${address}`);
    };
    static readonly #hostApps = (machine: Machine, owner: string, rows: Secrets<'installed'>) => {
        const storage = Machine.#createStorage(machine, rows);
        const { guard, forwarded } = Machine;
        const port = 9091;
        const { address, labels } = machine.route(guard, port, {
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
        machine.runContainer(
            guard,
            {
                image: machine.pull(images.authelia),
                envs: Array.map(['AUTHELIA_SESSION_SECRET', 'AUTHELIA_STORAGE_ENCRYPTION_KEY'] as const, (row) => interpolate`${row}=${secret(rows[row])}`),
                uploads: [
                    { file: '/config/configuration.yml', content: jsonStringify(configuration) },
                    { file: '/config/users.yml', content: jsonStringify({ users: { owner: { displayname: 'Owner', email: owner, password: secret(rows.AUTHELIA_OWNER_PASSWORD_HASH) } } }) },
                ],
                mounts: [{ type: 'volume', source: machine.createVolume(guard), target: '/var/lib/authelia' }],
                labels,
            },
            { dependsOn: [Machine.#proxy(machine)] },
        );
        return { network: output(machine.network), storage, office: Machine.#office(machine) };
    };

    static readonly createBuckets = (name: string, storage: Output<Storage>, buckets: Effect.Success<ReturnType<typeof planContainer>>['buckets']) => {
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
    } as const;
    static readonly install = (rows: Secrets<'installed'>) => Effect.sync(() => Machine.#hostApps(Machine.on(Machine.local.host, { hub: rows }), Machine.local.owner, rows));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Machine };
