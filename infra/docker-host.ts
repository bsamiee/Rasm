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

const registryAuth = Config.all({ username: Config.NonEmptyString('DOCKERHUB_USERNAME'), token: Config.Redacted('DOCKERHUB_TOKEN') }).pipe(
    Config.map(({ username, token }) => [{ address: 'registry-1.docker.io', username, password: secret(Redacted.value(token)) }]),
    Config.option,
    Config.map(Option.getOrUndefined),
);
const autheliaSecrets = Schema.Struct(Struct.Record(['AUTHELIA_OWNER_PASSWORD_HASH', 'AUTHELIA_SESSION_SECRET', 'AUTHELIA_STORAGE_ENCRYPTION_KEY'], Schema.NonEmptyString)).pipe(Config.schema);
const decodeNetwork = Schema.decodeUnknownPromise(Schema.NonEmptyString);

// --- [SERVICES] ------------------------------------------------------------------------

class DockerHost extends Data.Class<{ readonly domain: string; readonly provider: Provider; readonly buildProvider: dockerBuild.Provider; readonly network: Input<string> }> {
    // --- [CONSTRUCTION]

    static readonly stackName = (domain: string) => `local.${domain}`;
    static readonly #connect = Effect.fnUntraced(function* (domain: string, network: (stackName: string, provider: Provider) => Input<string>) {
        const stackName = DockerHost.stackName(domain);
        const provider = new Provider(stackName, { registryAuth: yield* registryAuth });
        return new DockerHost({ domain, provider, buildProvider: new dockerBuild.Provider(stackName), network: network(stackName, provider) });
    });
    static readonly fromStackReference = (domain: string) => DockerHost.#connect(domain, (stackName) => new StackReference(`${getOrganization()}/${getProject()}/${stackName}`).requireOutput('network').apply(decodeNetwork));

    // --- [IDENTITY]

    static readonly authService = 'auth';
    static readonly authResponseHeaders = { id: 'Remote-User', email: 'Remote-Email' } as const;

    get ownerEmail() {
        return `owner@${this.domain}`;
    }

    // --- [ROUTING]

    route(service: string, port: number, extraLabels: Readonly<Record<string, string>> = {}) {
        const hostname = `${service}.${this.domain}`;
        const traefikLabels = { 'traefik.enable': 'true', [`traefik.http.routers.${service}.rule`]: `Host(\`${hostname}\`)`, [`traefik.http.routers.${service}.entrypoints`]: 'websecure' satisfies keyof typeof ENTRYPOINTS, [`traefik.http.services.${service}.loadbalancer.server.port`]: `${port}`, ...extraLabels };
        return { hostname, labels: Record.collect(traefikLabels, (label, value) => ({ label, value })) };
    }

    // --- [CONTAINERS]

    pull(image: string) {
        const name = image.includes('@sha256:') ? image : interpolate`${image}@${getRegistryImageOutput({ name: image }, { provider: this.provider }).sha256Digest}`;
        return new RemoteImage(`local-${image.split('@')[0]}`, { name }, { provider: this.provider }).repoDigest;
    }

    buildImage(name: string, { dockerfile, context }: Effect.Success<ReturnType<typeof planContainer>>['image']) {
        return new dockerBuild.Image(`local-${name}`, { dockerfile: { inline: dockerfile }, context, tags: [name], push: false, load: true, buildOnPreview: false, buildArgs: { BUILDKIT_DOCKERFILE_CHECK: 'error=true' } }, { provider: this.buildProvider }).digest;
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
                ...UndefinedOr.map(tests, (command) => ({ healthcheck: { tests: [...command], interval: '10s' } })),
                ...args,
                envs: output(envs).apply((variables = []) => ['NO_COLOR=1', ...variables]),
            },
            { provider: this.provider, ...options },
        );
    }

    // --- [STACK]

    static readonly stack = (domain: string) => ({
        stackName: DockerHost.stackName(domain),
        program: Effect.gen(function* () {
            const secrets = yield* autheliaSecrets;
            const dockerHost = yield* DockerHost.#connect(domain, (stackName, provider) => new Network(stackName, { name: getProject() }, { provider }).name);
            const { authService, authResponseHeaders } = DockerHost;
            const proxy = dockerHost.runContainer('traefik', {
                tests: ['CMD', 'traefik', 'healthcheck'],
                image: dockerHost.pull(images.traefik),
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
                // The public proxy and Tailscale Serve own these ports on the other host addresses.
                ports: Record.values(ENTRYPOINTS).map((port) => ({ ip: '127.0.0.1', internal: port, external: port })),
                mounts: [
                    { type: 'bind', source: '/var/run/docker.sock', target: '/var/run/docker.sock', readOnly: true },
                    { type: 'volume', source: dockerHost.createVolume('traefik'), target: '/var/lib/traefik' },
                ],
            });
            const afterProxy = { dependsOn: [proxy] };
            const authRoute = dockerHost.route(authService, 9091, {
                [`traefik.http.middlewares.${authService}-check.forwardauth.address`]: `http://${authService}:9091/api/authz/forward-auth`,
                [`traefik.http.middlewares.${authService}-check.forwardauth.authResponseHeaders`]: Record.values(authResponseHeaders).join(','),
                ...Record.mapEntries(authResponseHeaders, (header) => [`traefik.http.middlewares.${authService}-strip.headers.customrequestheaders.${header}`, '']),
                [`traefik.http.middlewares.${authService}.chain.middlewares`]: `${authService}-strip,${authService}-check`,
            });
            const configuration = {
                access_control: { default_policy: 'bypass', rules: [{ domain: `*.${domain}`, resources: [`^${RegExp.escape(Session.paths.signIn)}([?].*)?$`], policy: 'one_factor' }] },
                authentication_backend: { file: { path: '/config/users.yml' }, password_reset: { disable: true } },
                notifier: { filesystem: { filename: '/var/lib/authelia/notification.txt' } },
                ntp: { disable_startup_check: true },
                session: { cookies: [{ domain, authelia_url: `https://${authRoute.hostname}` }] },
                storage: { local: { path: '/var/lib/authelia/db.sqlite3' } },
            };
            dockerHost.runContainer(
                authService,
                {
                    tests: ['CMD', '/app/healthcheck.sh'],
                    image: dockerHost.pull(images.authelia),
                    envs: [interpolate`AUTHELIA_SESSION_SECRET=${secret(secrets.AUTHELIA_SESSION_SECRET)}`, interpolate`AUTHELIA_STORAGE_ENCRYPTION_KEY=${secret(secrets.AUTHELIA_STORAGE_ENCRYPTION_KEY)}`],
                    uploads: [
                        { file: '/config/configuration.yml', content: jsonStringify(configuration) },
                        { file: '/config/users.yml', content: jsonStringify({ users: { owner: { displayname: 'Owner', email: dockerHost.ownerEmail, password: secret(secrets.AUTHELIA_OWNER_PASSWORD_HASH) } } }) },
                    ],
                    mounts: [{ type: 'volume', source: dockerHost.createVolume(authService), target: '/var/lib/authelia' }],
                    labels: authRoute.labels,
                },
                afterProxy,
            );
            const gotenbergRoute = dockerHost.route('gotenberg', 3000);
            const gotenberg = dockerHost.runContainer('gotenberg', { tests: ['CMD', 'curl', '--fail', '--silent', 'http://127.0.0.1:3000/health'], image: dockerHost.pull(images.gotenberg), labels: gotenbergRoute.labels }, afterProxy);
            return { network: dockerHost.network, gotenberg: gotenberg.urn.apply(() => `https://${gotenbergRoute.hostname}`) };
        }),
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DockerHost };
