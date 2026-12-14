import { Container, type ContainerArgs, getRegistryImageOutput, Network, Provider, RemoteImage, Volume } from '@pulumi/docker';
import dockerBuild from '@pulumi/docker-build';
import { type CustomResourceOptions, getOrganization, getProject, type Input, interpolate, jsonStringify, output, secret, StackReference } from '@pulumi/pulumi';
import { Session } from '@rasm/web-hosting/auth/session';
import type { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { Config, Data, Effect, Option, Record, Redacted, Schema, Struct, UndefinedOr } from 'effect';
import manifest from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENTRYPOINTS = { web: 80, websecure: 443 } as const;
const { images } = manifest.nx.metadata.docker;

// --- [MODELS] --------------------------------------------------------------------------

const Hub = Config.all({ username: Config.NonEmptyString('DOCKERHUB_USERNAME'), token: Config.Redacted('DOCKERHUB_TOKEN') }).pipe(
    Config.map(({ username, token }) => [{ address: 'registry-1.docker.io', username, password: secret(Redacted.value(token)) }]),
    Config.option,
    Config.map(Option.getOrUndefined),
);
const Authelia = Schema.Struct(Struct.Record(['AUTHELIA_OWNER_PASSWORD_HASH', 'AUTHELIA_SESSION_SECRET', 'AUTHELIA_STORAGE_ENCRYPTION_KEY'], Schema.NonEmptyString)).pipe(Config.schema);
const decodeNetwork = Schema.decodeUnknownPromise(Schema.NonEmptyString);

// --- [SERVICES] ------------------------------------------------------------------------

class Machine extends Data.Class<{
    readonly zone: string;
    readonly provider: Provider;
    readonly builder: dockerBuild.Provider;
    readonly network: Input<string>;
}> {
    // --- [CONSTRUCTION]

    static readonly host = (zone: string) => `local.${zone}`;
    static readonly #connect = Effect.fnUntraced(function* (zone: string, network: (host: string, provider: Provider) => Input<string>) {
        const host = Machine.host(zone);
        const provider = new Provider(host, { registryAuth: yield* Hub });
        return new Machine({ zone, provider, builder: new dockerBuild.Provider(host), network: network(host, provider) });
    });
    static readonly join = (zone: string) => Machine.#connect(zone, (host) => new StackReference(`${getOrganization()}/${getProject()}/${host}`).requireOutput('network').apply(decodeNetwork));

    // --- [IDENTITY]

    static readonly guard = 'auth';
    static readonly forwarded = { id: 'Remote-User', email: 'Remote-Email' } as const;

    get owner() {
        return `owner@${this.zone}`;
    }

    // --- [ROUTING]

    route(service: string, port: number, extra: Readonly<Record<string, string>> = {}) {
        const address = `${service}.${this.zone}`;
        const stated = {
            'traefik.enable': 'true',
            [`traefik.http.routers.${service}.rule`]: `Host(\`${address}\`)`,
            [`traefik.http.routers.${service}.entrypoints`]: 'websecure' satisfies keyof typeof ENTRYPOINTS,
            [`traefik.http.services.${service}.loadbalancer.server.port`]: `${port}`,
            ...extra,
        };
        return { address, labels: Record.collect(stated, (label, value) => ({ label, value })) };
    }

    // --- [CONTAINERS]

    pull(image: string) {
        const name = image.includes('@sha256:') ? image : interpolate`${image}@${getRegistryImageOutput({ name: image }, { provider: this.provider }).sha256Digest}`;
        return new RemoteImage(`local-${image.split('@')[0]}`, { name }, { provider: this.provider }).repoDigest;
    }

    buildImage(name: string, { dockerfile, context }: Effect.Success<ReturnType<typeof planContainer>>['image']) {
        return new dockerBuild.Image(`local-${name}`, { dockerfile: { inline: dockerfile }, context, tags: [name], push: false, load: true, buildOnPreview: false, buildArgs: { BUILDKIT_DOCKERFILE_CHECK: 'error=true' } }, { provider: this.builder }).digest;
    }

    createVolume(volume: string, options: CustomResourceOptions = {}) {
        return new Volume(`local-${volume}`, { name: volume }, { provider: this.provider, ...options }).name;
    }

    runContainer(service: string, { tests, envs, ...args }: Omit<ContainerArgs, 'name' | 'networksAdvanced' | 'restart' | 'logDriver' | 'logOpts' | 'wait' | 'healthcheck'> & { readonly tests?: readonly string[] }, options: CustomResourceOptions = {}) {
        return new Container(
            `local-${service}`,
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
                envs: output(envs).apply((rows = []) => ['NO_COLOR=1', ...rows]),
            },
            { provider: this.provider, ...options },
        );
    }

    // --- [STACK]

    static readonly install = (zone: string) => ({
        stackName: Machine.host(zone),
        program: Effect.gen(function* () {
            const sealed = yield* Authelia;
            const machine = yield* Machine.#connect(zone, (host, provider) => new Network(host, { name: getProject() }, { provider }).name);
            const { guard, forwarded } = Machine;
            const proxy = machine.runContainer('traefik', {
                tests: ['CMD', 'traefik', 'healthcheck'],
                image: machine.pull(images.traefik),
                envs: [
                    ...Record.collect(ENTRYPOINTS, (name, port) => `TRAEFIK_ENTRYPOINTS_${name.toUpperCase()}_ADDRESS=:${port}`),
                    'TRAEFIK_ENTRYPOINTS_WEB_HTTP_REDIRECTIONS_ENTRYPOINT_TO=websecure',
                    'TRAEFIK_ENTRYPOINTS_WEBSECURE_HTTP_TLS=true',
                    'TRAEFIK_ENTRYPOINTS_WEBSECURE_TRANSPORT_RESPONDINGTIMEOUTS_READTIMEOUT=30m',
                    'TRAEFIK_LOG_NOCOLOR=true',
                    'TRAEFIK_PING=true',
                    'TRAEFIK_PROVIDERS_DOCKER=true',
                    'TRAEFIK_PROVIDERS_DOCKER_EXPOSEDBYDEFAULT=false',
                ],
                ports: Record.values(ENTRYPOINTS).map((port) => ({ internal: port, external: port })),
                mounts: [
                    { type: 'bind', source: '/var/run/docker.sock', target: '/var/run/docker.sock', readOnly: true },
                    { type: 'volume', source: machine.createVolume('traefik'), target: '/var/lib/traefik' },
                ],
            });
            const routed = { dependsOn: [proxy] };
            const auth = machine.route(guard, 9091, {
                [`traefik.http.middlewares.${guard}-check.forwardauth.address`]: `http://${guard}:9091/api/authz/forward-auth`,
                [`traefik.http.middlewares.${guard}-check.forwardauth.authResponseHeaders`]: Record.values(forwarded).join(','),
                ...Record.mapEntries(forwarded, (header) => [`traefik.http.middlewares.${guard}-strip.headers.customrequestheaders.${header}`, '']),
                [`traefik.http.middlewares.${guard}.chain.middlewares`]: `${guard}-strip,${guard}-check`,
            });
            const configuration = {
                access_control: { default_policy: 'bypass', rules: [{ domain: `*.${zone}`, resources: [`^${RegExp.escape(Session.paths.signIn)}([?].*)?$`], policy: 'one_factor' }] },
                authentication_backend: { file: { path: '/config/users.yml' }, password_reset: { disable: true } },
                notifier: { filesystem: { filename: '/var/lib/authelia/notification.txt' } },
                ntp: { disable_startup_check: true },
                session: { cookies: [{ domain: zone, authelia_url: `https://${auth.address}` }] },
                storage: { local: { path: '/var/lib/authelia/db.sqlite3' } },
            };
            machine.runContainer(
                guard,
                {
                    tests: ['CMD', '/app/healthcheck.sh'],
                    image: machine.pull(images.authelia),
                    envs: [interpolate`AUTHELIA_SESSION_SECRET=${secret(sealed.AUTHELIA_SESSION_SECRET)}`, interpolate`AUTHELIA_STORAGE_ENCRYPTION_KEY=${secret(sealed.AUTHELIA_STORAGE_ENCRYPTION_KEY)}`],
                    uploads: [
                        { file: '/config/configuration.yml', content: jsonStringify(configuration) },
                        { file: '/config/users.yml', content: jsonStringify({ users: { owner: { displayname: 'Owner', email: machine.owner, password: secret(sealed.AUTHELIA_OWNER_PASSWORD_HASH) } } }) },
                    ],
                    mounts: [{ type: 'volume', source: machine.createVolume(guard), target: '/var/lib/authelia' }],
                    labels: auth.labels,
                },
                routed,
            );
            const office = machine.route('office', 3000);
            const gotenberg = machine.runContainer('office', { tests: ['CMD', 'curl', '--fail', '--silent', 'http://127.0.0.1:3000/health'], image: machine.pull(images.gotenberg), labels: office.labels }, routed);
            return { network: machine.network, office: gotenberg.urn.apply(() => `https://${office.address}`) };
        }),
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Machine };
