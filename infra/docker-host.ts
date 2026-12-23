import { hash } from 'node:crypto';
import { Container, type ContainerArgs, getRegistryImageOutput, Network, Provider, RemoteImage, Volume } from '@pulumi/docker';
import dockerBuild from '@pulumi/docker-build';
import { type CustomResourceOptions, getOrganization, getProject, type Input, interpolate, jsonStringify, output, secret, StackReference } from '@pulumi/pulumi';
import { run } from '@rasm/process/child/run';
import { Session } from '@rasm/web-hosting/auth/session';
import type { planContainer } from '@rasm/web-hosting/deploy/container.node';
import { Config, Data, Effect, Option, Record, Redacted, Schema, Struct, UndefinedOr } from 'effect';
import { Inventory } from '#/inventory';
import manifest from '#/package.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const AUTH_PORT = 9091;
const GOTENBERG_PORT = 3000;
const { images } = manifest.nx.metadata.docker;

const registryAuth = Config.all({ username: Config.NonEmptyString('DOCKERHUB_USERNAME'), token: Config.Redacted('DOCKERHUB_TOKEN') }).pipe(
    Config.map(({ username, token }) => [{ address: 'registry-1.docker.io', username, password: secret(Redacted.value(token)) }]),
    Config.option,
    Config.map(Option.getOrUndefined),
);
const autheliaSecrets = Schema.Struct(Struct.Record(['AUTHELIA_OWNER_PASSWORD_HASH', 'AUTHELIA_SESSION_SECRET', 'AUTHELIA_STORAGE_ENCRYPTION_KEY'], Schema.NonEmptyString)).pipe(Config.schema);

// --- [TYPES] ---------------------------------------------------------------------------

class DockerHost extends Data.Class<{ readonly site: Effect.Success<ReturnType<typeof DockerHost.site>>; readonly provider: Provider; readonly buildProvider: dockerBuild.Provider; readonly network: Input<string> }> {
    static readonly site = Effect.fnUntraced(function* (domain: string) {
        const { engines, preview, endpoint } = yield* Inventory.docker;
        const host = yield* Config.NonEmptyString('DOCKER_HOST').pipe(Config.withDefault(endpoint));
        const { ID, Name } = yield* Effect.flatMap(run(['docker', '--host', host, 'info', '--format', '{{json .}}']), ({ stdout }) => decodeEngine(stdout));
        const engine = engines.includes(Name) ? Name : null;
        return { preview, host, domain, engine, stackName: ['local', engine ?? hash('sha256', ID).slice(0, 12), domain].join('.'), origin: (hostname: string) => new URL(`https://${hostname}:${preview.ports.websecure}`).origin };
    });

    static readonly #connect = Effect.fnUntraced(function* (site: DockerHost['site'], network: (stackName: string, provider: Provider) => Input<string>) {
        const { stackName, host } = site;
        const registries = yield* registryAuth;
        const provider = new Provider(stackName, { host, registryAuth: registries });
        return new DockerHost({ site, provider, buildProvider: new dockerBuild.Provider(stackName, { host, registries }), network: network(stackName, provider) });
    });
    static readonly fromStackReference = (site: DockerHost['site']) => DockerHost.#connect(site, (stackName) => new StackReference(site.engine === null ? stackName : `${getOrganization()}/${getProject()}/${stackName}`).requireOutput('network').apply(decodeNetwork));

    // --- [IDENTITY]

    static readonly authService = 'auth';
    static readonly authResponseHeaders = { id: 'Remote-User', email: 'Remote-Email' } as const;

    get ownerEmail() {
        return `owner@${this.site.domain}`;
    }

    // --- [CONTAINERS]

    route(service: string, port: number, extraLabels: Readonly<Record<string, string>> = {}) {
        const hostname = `${service}.${this.site.domain}`;
        const traefikLabels = { 'traefik.enable': 'true', [`traefik.http.routers.${service}.rule`]: `Host(\`${hostname}\`)`, [`traefik.http.routers.${service}.entrypoints`]: 'websecure', [`traefik.http.services.${service}.loadbalancer.server.port`]: `${port}`, ...extraLabels };
        return { hostname, labels: Record.collect(traefikLabels, (label, value) => ({ label, value })) };
    }

    pull(image: string) {
        const name = image.includes('@sha256:') ? image : interpolate`${image}@${getRegistryImageOutput({ name: image }, { provider: this.provider }).sha256Digest}`;
        return new RemoteImage(`local-${image.split('@')[0]}`, { name }, { provider: this.provider }).repoDigest;
    }

    buildImage(name: string, { dockerfile, context }: Effect.Success<ReturnType<typeof planContainer>>['image']) {
        return new dockerBuild.Image(`local-${name}`, { builder: { name: 'default' }, dockerfile: { inline: dockerfile }, context, tags: [name], push: false, load: true, buildOnPreview: false, buildArgs: { BUILDKIT_DOCKERFILE_CHECK: 'error=true' } }, { provider: this.buildProvider }).digest;
    }

    createVolume(volume: string, options: CustomResourceOptions = {}) {
        return new Volume(`local-${volume}`, { name: volume }, { provider: this.provider, ...options }).name;
    }

    runContainer(service: string, { tests, envs, ...args }: Omit<ContainerArgs, 'name' | 'networksAdvanced' | 'restart' | 'wait' | 'healthcheck'> & { readonly tests?: readonly string[] }, options: CustomResourceOptions = {}) {
        return new Container(
            `local-${service}`,
            {
                name: service,
                networksAdvanced: [{ name: this.network }],
                restart: 'unless-stopped',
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

    static readonly stack = (site: DockerHost['site']) => ({
        stackName: site.stackName,
        program: Effect.gen(function* () {
            const {
                domain,
                preview: { address, ports, socket },
            } = site;
            const secrets = yield* autheliaSecrets;
            const { tlsFile, ...defaultCertificate } = Record.map({ tlsFile: 'tls.yml', certFile: 'preview.crt', keyFile: 'preview.key' }, (file) => `/etc/traefik/${file}`);
            const dockerHost = yield* DockerHost.#connect(site, (stackName, provider) => new Network(stackName, { name: getProject() }, { provider }).name);
            const { authService, authResponseHeaders } = DockerHost;
            const proxy = dockerHost.runContainer('traefik', {
                tests: ['CMD', 'traefik', 'healthcheck'],
                image: dockerHost.pull(images.traefik),
                envs: [
                    ...Record.collect(ports, (name, port) => `TRAEFIK_ENTRYPOINTS_${name.toUpperCase()}_ADDRESS=:${port}`),
                    'TRAEFIK_ENTRYPOINTS_WEB_HTTP_REDIRECTIONS_ENTRYPOINT_TO=websecure',
                    'TRAEFIK_ENTRYPOINTS_WEBSECURE_HTTP_TLS=true',
                    'TRAEFIK_ENTRYPOINTS_WEBSECURE_TRANSPORT_RESPONDINGTIMEOUTS_READTIMEOUT=30m',
                    'TRAEFIK_LOG_NOCOLOR=true',
                    'TRAEFIK_PING=true',
                    `TRAEFIK_PROVIDERS_FILE_FILENAME=${tlsFile}`,
                    'TRAEFIK_PROVIDERS_DOCKER=true',
                    'TRAEFIK_PROVIDERS_DOCKER_EXPOSEDBYDEFAULT=false',
                ],
                ports: Record.values(ports).map((port) => ({ ip: address, internal: port, external: port })),
                uploads: [
                    { file: tlsFile, content: jsonStringify({ tls: { stores: { default: { defaultCertificate } } } }) },
                    { file: defaultCertificate.certFile, content: yield* Config.NonEmptyString('PREVIEW_CERTIFICATE') },
                    { file: defaultCertificate.keyFile, content: secret(Redacted.value(yield* Config.Redacted('PREVIEW_PRIVATE_KEY'))) },
                ],
                mounts: [{ type: 'bind', source: socket, target: socket, readOnly: true }],
            });
            const afterProxy = { dependsOn: [proxy] };
            const authRoute = dockerHost.route(authService, AUTH_PORT, {
                [`traefik.http.middlewares.${authService}-check.forwardauth.address`]: `http://${authService}:${AUTH_PORT}/api/authz/forward-auth`,
                [`traefik.http.middlewares.${authService}-check.forwardauth.authResponseHeaders`]: Record.values(authResponseHeaders).join(','),
                ...Record.mapEntries(authResponseHeaders, (header) => [`traefik.http.middlewares.${authService}-strip.headers.customrequestheaders.${header}`, '']),
                [`traefik.http.middlewares.${authService}.chain.middlewares`]: `${authService}-strip,${authService}-check`,
            });
            const configuration = {
                access_control: { default_policy: 'bypass', rules: [{ domain: `*.${domain}`, resources: [`^${RegExp.escape(Session.paths.signIn)}([?].*)?$`], policy: 'one_factor' }] },
                authentication_backend: { file: { path: '/config/users.yml' }, password_reset: { disable: true } },
                notifier: { filesystem: { filename: '/var/lib/authelia/notification.txt' } },
                ntp: { disable_startup_check: true },
                session: { cookies: [{ domain, authelia_url: site.origin(authRoute.hostname) }] },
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
            const gotenbergRoute = dockerHost.route('gotenberg', GOTENBERG_PORT);
            const gotenberg = dockerHost.runContainer('gotenberg', { tests: ['CMD', 'curl', '--fail', '--silent', `http://127.0.0.1:${GOTENBERG_PORT}/health`], image: dockerHost.pull(images.gotenberg), labels: gotenbergRoute.labels }, afterProxy);
            return { network: dockerHost.network, gotenberg: gotenberg.urn.apply(() => site.origin(gotenbergRoute.hostname)) };
        }),
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEngine = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct(Struct.Record(['ID', 'Name'], Schema.NonEmptyString))));
const decodeNetwork = Schema.decodeUnknownPromise(Schema.NonEmptyString);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DockerHost };
