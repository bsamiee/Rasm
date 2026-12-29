import { hash } from 'node:crypto';
import { hostname } from 'node:os';
import { Container, type ContainerArgs, Network, Provider, RemoteImage, Volume } from '@pulumi/docker';
import dockerBuild from '@pulumi/docker-build';
import { getOrganization, getProject, type Input, interpolate, jsonStringify, secret, StackReference } from '@pulumi/pulumi';
import { runProcess } from '@rasm/process/run';
import { Session } from '@rasm/web-hosting/auth/session';
import { Config, Data, Effect, Option, Record, Redacted, Schema, Struct, UndefinedOr } from 'effect';
import type { Inventory } from '#/inventory';
import manifest from '#/package.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const { images } = manifest.nx.metadata.docker;

const registryAuth = Config.all({ username: Config.NonEmptyString('DOCKERHUB_USERNAME'), token: Config.Redacted('DOCKERHUB_TOKEN') }).pipe(
    Config.map(({ username, token }) => [{ address: 'registry-1.docker.io', username, password: secret(Redacted.value(token)) }]),
    Config.option,
    Config.map(Option.getOrUndefined),
);
const autheliaSecrets = Schema.Struct(Struct.Record(['AUTHELIA_OWNER_PASSWORD_HASH', 'AUTHELIA_SESSION_SECRET', 'AUTHELIA_STORAGE_ENCRYPTION_KEY'], Schema.NonEmptyString)).pipe(Config.schema);

// --- [TYPES] ---------------------------------------------------------------------------

class DockerHost extends Data.Class<{ readonly engine: Effect.Success<ReturnType<typeof DockerHost.readEngine>>; readonly provider: Provider; readonly buildProvider: dockerBuild.Provider; readonly network: Input<string> }> {
    static readonly readEngine = Effect.fnUntraced(function* (domain: string, { engines, preview, machines }: Inventory['docker']) {
        const hostName = hostname().toLowerCase();
        const endpoint = Record.findFirst(machines, ({ fqdn }, name) => [name, `${name}.local`, fqdn].some((candidate) => candidate.toLowerCase() === hostName)).pipe(
            Option.flatMapNullishOr(([, { dockerHost }]) => dockerHost),
            Option.flatMap((name) => Record.get(machines, name)),
            Option.match({ onNone: () => `unix://${preview.socket}`, onSome: ({ fqdn, user }) => `ssh://${user}@${fqdn}` }),
        );
        const host = yield* Config.NonEmptyString('DOCKER_HOST').pipe(Config.withDefault(endpoint));
        const { ID, Name } = yield* Effect.flatMap(runProcess(['docker', '--host', host, 'info', '--format', '{{json .}}']), ({ stdout }) => decodeEngine(stdout));
        const name = engines.includes(Name) ? Name : null;
        return { preview, host, domain, name, stackName: ['local', name ?? hash('sha256', ID).slice(0, 12), domain].join('.') };
    });

    static readonly #connect = Effect.fnUntraced(function* (engine: DockerHost['engine'], network: (stackName: string, provider: Provider) => Input<string>) {
        const { stackName, host } = engine;
        const registries = yield* registryAuth;
        const provider = new Provider(stackName, { host, context: '', registryAuth: registries });
        return new DockerHost({ engine, provider, buildProvider: new dockerBuild.Provider(stackName, { host, registries }), network: network(stackName, provider) });
    });
    static readonly fromStackReference = (engine: DockerHost['engine']) => DockerHost.#connect(engine, (stackName) => new StackReference(engine.name === null ? stackName : `${getOrganization()}/${getProject()}/${stackName}`).requireOutput('network').apply(decodeNetwork));

    // --- [IDENTITY]

    static readonly authService = 'auth';
    static readonly #authResponseHeaders = { id: 'Remote-User', email: 'Remote-Email' } as const;

    get identity() {
        const email = `owner@${this.engine.domain}`;
        return { provider: { _tag: 'ForwardAuth' as const, ...DockerHost.#authResponseHeaders, logout: `${this.route(DockerHost.authService).origin}/logout` }, allowedEmails: [email] as const };
    }

    // --- [CONTAINERS]

    route(service: string, extraLabels: Readonly<Record<string, string>> | false = {}) {
        const serviceHost = `${service}.${this.engine.domain}`;
        const labels = { 'traefik.enable': 'true', [`traefik.http.routers.${service}.rule`]: `Host(\`${serviceHost}\`)`, [`traefik.http.routers.${service}.entrypoints`]: 'websecure', ...extraLabels };
        return { origin: new URL(`https://${serviceHost}:${this.engine.preview.ports.websecure}`).origin, labels: Record.collect(labels, (label, value) => ({ label, value })) };
    }

    #runContainer(service: string, { image, tests, envs = [], ...args }: Omit<ContainerArgs, 'envs' | 'healthcheck' | 'image' | 'name'> & { readonly image: string; readonly tests?: readonly string[]; readonly envs?: readonly Input<string>[] }) {
        const { provider } = this;
        return new Container(
            service,
            {
                name: service,
                networksAdvanced: [{ name: this.network }],
                restart: 'unless-stopped',
                wait: true,
                destroyGraceSeconds: 30,
                ...UndefinedOr.map(tests, (command) => ({ healthcheck: { tests: [...command], startPeriod: '1m' } })),
                ...args,
                image: new RemoteImage(service, { name: image }, { provider }).repoDigest,
                envs: ['NO_COLOR=1', ...envs],
            },
            { provider },
        );
    }

    static readonly createStack = (engine: DockerHost['engine']) => ({
        name: engine.stackName,
        resources: Effect.gen(function* () {
            const {
                domain,
                preview: { address, ports, socket },
            } = engine;
            const { AUTHELIA_OWNER_PASSWORD_HASH, ...environment } = yield* autheliaSecrets;
            const { tlsFile, ...defaultCertificate } = Record.map({ tlsFile: 'tls.yml', certFile: 'preview.crt', keyFile: 'preview.key' }, (file) => `/etc/traefik/${file}`);
            const dockerHost = yield* DockerHost.#connect(engine, (stackName, provider) => new Network(stackName, { name: getProject() }, { provider }).name);
            const { authService } = DockerHost;
            const {
                allowedEmails: [email],
            } = dockerHost.identity;
            dockerHost.#runContainer('traefik', {
                tests: ['CMD', 'traefik', 'healthcheck'],
                image: images.traefik,
                envs: [
                    ...Record.collect(ports, (name, port) => `TRAEFIK_ENTRYPOINTS_${name.toUpperCase()}_ADDRESS=:${port}`),
                    'TRAEFIK_ENTRYPOINTS_WEB_HTTP_REDIRECTIONS_ENTRYPOINT_TO=websecure',
                    'TRAEFIK_ENTRYPOINTS_WEBSECURE_HTTP_TLS=true',
                    'TRAEFIK_ENTRYPOINTS_WEBSECURE_TRANSPORT_RESPONDINGTIMEOUTS_READTIMEOUT=30m',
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
            const authRoute = dockerHost.route(authService, {
                [`traefik.http.middlewares.${authService}-check.forwardauth.address`]: `http://${authService}:9091/api/authz/forward-auth`,
                [`traefik.http.middlewares.${authService}-check.forwardauth.authResponseHeaders`]: Record.values(DockerHost.#authResponseHeaders).join(','),
                ...Record.mapEntries(DockerHost.#authResponseHeaders, (header) => [`traefik.http.middlewares.${authService}-strip.headers.customrequestheaders.${header}`, '']),
                [`traefik.http.middlewares.${authService}.chain.middlewares`]: `${authService}-strip,${authService}-check`,
            });
            const configuration = {
                access_control: { default_policy: 'bypass', rules: [{ domain: `*.${domain}`, resources: [`^${RegExp.escape(Session.paths.signIn)}([?].*)?$`], policy: 'one_factor' }] },
                authentication_backend: { file: { path: '/config/users.yml' }, password_reset: { disable: true } },
                notifier: { filesystem: { filename: '/var/lib/authelia/notification.txt' } },
                ntp: { disable_startup_check: true },
                session: { cookies: [{ domain, authelia_url: authRoute.origin }] },
                storage: { local: { path: '/var/lib/authelia/db.sqlite3' } },
            };
            dockerHost.#runContainer(authService, {
                image: images.authelia,
                envs: Record.collect(environment, (key, value) => interpolate`${key}=${secret(value)}`),
                uploads: [
                    { file: '/config/configuration.yml', content: jsonStringify(configuration) },
                    { file: '/config/users.yml', content: jsonStringify({ users: { owner: { displayname: 'Owner', email, password: secret(AUTHELIA_OWNER_PASSWORD_HASH) } } }) },
                ],
                mounts: [{ type: 'volume', source: new Volume(authService, { name: authService }, { provider: dockerHost.provider }).name, target: '/var/lib/authelia' }],
                labels: authRoute.labels,
            });
            const { origin, labels } = dockerHost.route('gotenberg');
            const gotenberg = dockerHost.#runContainer('gotenberg', { tests: ['CMD', 'curl', '--fail', '--silent', 'http://127.0.0.1:3000/health'], image: images.gotenberg, labels });
            return { network: dockerHost.network, gotenberg: gotenberg.urn.apply(() => origin) };
        }),
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEngine = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct(Struct.Record(['ID', 'Name'], Schema.NonEmptyString))));
const decodeNetwork = Schema.decodeUnknownPromise(Schema.NonEmptyString);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DockerHost };
