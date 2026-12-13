import { Provider as Cloudflare } from '@pulumi/cloudflare';
import { Container, type ContainerArgs, getRegistryImageOutput, Network, Provider, RemoteImage, Volume } from '@pulumi/docker';
import dockerBuild from '@pulumi/docker-build';
import { all, type CustomResourceOptions, getProject, type Input, interpolate, jsonStringify, output, secret } from '@pulumi/pulumi';
import { Session } from '@rasm/web-hosting/auth/session';
import type { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { Array, Config, Data, Effect, Record, Redacted, Struct, UndefinedOr } from 'effect';
import manifest from '#/package.json' with { type: 'json' };
import { Store } from '#/store';
import { Workspace } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type Site = Effect.Success<typeof Machine.local>;
type Secrets = Readonly<Record<(typeof Machine.secrets)[number], string>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENTRYPOINTS = { web: 80, websecure: 443 } as const;
const { images } = manifest.nx.metadata.docker;

// --- [SERVICES] ------------------------------------------------------------------------

class Machine extends Data.Class<{
    readonly name: string;
    readonly zone: string;
    readonly provider: Provider;
    readonly builder: dockerBuild.Provider;
    readonly network: Input<string>;
}> {
    // --- [IDENTITY]

    static readonly local = Effect.map(Workspace.read, (workspace) => {
        const name = 'local';
        const zone = `${workspace.name}.localhost`;
        return { name, zone, host: `${name}.${zone}`, owner: `owner@${zone}` };
    });

    // --- [CONSTRUCTION]

    static readonly connect = ({ name, zone, host }: Site, { network, hub }: { readonly network?: Input<string>; readonly hub?: Readonly<Record<'DOCKERHUB_USERNAME' | 'DOCKERHUB_TOKEN', string>> | undefined }) => {
        const registryAuth = UndefinedOr.map(hub, (rows) => [{ address: 'registry-1.docker.io', username: rows.DOCKERHUB_USERNAME, password: rows.DOCKERHUB_TOKEN }]);
        const provider = new Provider(host, { registryAuth });
        return new Machine({ name, zone, provider, builder: new dockerBuild.Provider(host), network: network ?? new Network(host, { name: getProject() }, { provider }).name });
    };

    // --- [ROUTING]

    static readonly entrypoint = 'websecure' satisfies keyof typeof ENTRYPOINTS;
    static readonly guard = 'auth';
    static readonly forwarded = { id: 'Remote-User', email: 'Remote-Email' } as const;

    route(service: string, port: number, extra: Readonly<Record<string, string>> = {}) {
        const address = `${service}.${this.zone}`;
        const stated = { 'traefik.enable': 'true', [`traefik.http.routers.${service}.rule`]: `Host(\`${address}\`)`, [`traefik.http.routers.${service}.entrypoints`]: Machine.entrypoint, [`traefik.http.services.${service}.loadbalancer.server.port`]: `${port}`, ...extra };
        return { address, labels: Record.collect(stated, (label, value) => ({ label, value })) };
    }

    // --- [CONTAINERS]

    static readonly #from = /^(?<lead>[\t ]*FROM[\t ]+(?:--\S+[\t ]+)*)(?<image>\S+)(?:[\t ]+AS[\t ]+(?<stage>\S+))?/gimu;

    digest(image: string) {
        return interpolate`${image}@${getRegistryImageOutput({ name: image }, { provider: this.provider }).sha256Digest}`;
    }

    pull(image: string, { digest, ...options }: CustomResourceOptions & { readonly digest?: Input<string> } = {}) {
        return new RemoteImage(`${this.name}-${image}`, { name: digest === undefined ? this.digest(image) : interpolate`${image}@${digest}` }, { provider: this.provider, ...options }).repoDigest;
    }

    buildImage(name: string, inline: Input<string>, { cache, ...args }: Pick<dockerBuild.ImageArgs, 'context' | 'labels' | 'registries'> & { readonly cache?: string } = {}) {
        const stored = cache === undefined ? { load: true } : { exports: [{ registry: { annotations: args.labels } }], ...Struct.Record(['cacheFrom', 'cacheTo'], [{ registry: { ref: cache } }]) };
        const based = output(inline).apply((text) => {
            const declarations = Array.fromIterable(text.matchAll(Machine.#from));
            const local = new Set(['scratch', ...declarations.flatMap(({ groups }) => Array.fromNullishOr(groups?.['stage']?.toLowerCase()))]);
            const bases = new Set(declarations.flatMap(({ groups }) => Array.fromNullishOr(groups?.['image'])).filter((image) => !local.has(image.toLowerCase()) && !/[@$]/u.test(image)));
            return all(Record.fromIterableWith(bases, (image) => [image, this.digest(image)])).apply((pinned) => text.replaceAll(Machine.#from, (line: string, lead: string, image: string) => `${lead}${pinned[image] ?? image}${line.slice(lead.length + image.length)}`));
        });
        return new dockerBuild.Image(`${this.name}-${name}`, { dockerfile: { inline: based }, context: { location: '-' }, tags: [name], push: false, buildOnPreview: false, ...stored, buildArgs: { BUILDKIT_DOCKERFILE_CHECK: 'error=true' }, ...args }, { provider: this.builder }).digest;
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

    static readonly #proxy = (machine: Machine) => {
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
    };
    static readonly #office = (machine: Machine, options: CustomResourceOptions) => {
        const name = 'office';
        const port = 3000;
        const { address, labels } = machine.route(name, port);
        const serving = machine.runContainer(name, { tests: ['CMD', 'curl', '--fail', '--silent', `http://127.0.0.1:${port}/health`], image: machine.pull(images.gotenberg), labels }, options);
        return serving.urn.apply(() => `https://${address}`);
    };
    static readonly #hostApps = (machine: Machine, owner: string, rows: Secrets) => {
        const routed = { dependsOn: [Machine.#proxy(machine)] };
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
            routed,
        );
        return { network: output(machine.network), office: Machine.#office(machine, routed) };
    };

    static readonly createBuckets = (name: string, buckets: Effect.Success<ReturnType<typeof planContainer>>['buckets']) =>
        Array.match(Record.toEntries(buckets), {
            onEmpty: () => Effect.succeed({ env: {}, dependsOn: [] }),
            onNonEmpty: Effect.fnUntraced(function* (entries) {
                const accountId = yield* Config.NonEmptyString('CLOUDFLARE_ACCOUNT_ID');
                const provider = new Cloudflare(name, { apiToken: Redacted.value(yield* Config.Redacted('CLOUDFLARE_API_TOKEN')) });
                const { endpoint, accessKeyId, secretAccessKey, configured } = Store(name, { accountId, buckets: entries, access: ['Write'] }, { provider });
                return { env: { AWS_ENDPOINT_URL_S3: endpoint.origin, AWS_REGION: 'auto', AWS_ACCESS_KEY_ID: accessKeyId, AWS_SECRET_ACCESS_KEY: secretAccessKey }, dependsOn: configured };
            }),
        });

    // --- [STACKS]

    static readonly secrets = ['AUTHELIA_OWNER_PASSWORD_HASH', 'AUTHELIA_SESSION_SECRET', 'AUTHELIA_STORAGE_ENCRYPTION_KEY', 'DOCKERHUB_TOKEN', 'DOCKERHUB_USERNAME'] as const;
    static readonly install = (site: Site, rows: Secrets) => Effect.sync(() => Machine.#hostApps(Machine.connect(site, { hub: rows }), site.owner, rows));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Machine };
