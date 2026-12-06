import { isAbsolute, join, relative, resolve, sep } from 'node:path';
import { pathToFileURL } from 'node:url';
import { getOutputsForTargetAndConfiguration, type ProjectGraphProjectNode, workspaceRoot } from '@nx/devkit';
import { all, getOrganization, getProject, secret, StackReference } from '@pulumi/pulumi';
import { WebApp } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { deployCloudflare } from '@rasm/web-hosting/cloudflare/deploy';
import { planContainer } from '@rasm/web-hosting/node/container';
import { Array, ByteSize, Cause, Config, ConfigProvider, Data, Effect, Option, Record, Redacted, Schema, Struct } from 'effect';
import manifest from '#/package.json' with { type: 'json' };
import { bucketed, hosts, local, Machine, Role } from '#/platform-stack';

// --- [TYPES] ---------------------------------------------------------------------------

type Target = Data.TaggedEnum<{
    Cloudflare: object;
    Container: { readonly host: keyof typeof hosts };
}>;
interface Deployment {
    readonly targets: readonly Target[];
    readonly limits: { readonly cpus: number; readonly memory: ByteSize.ByteSize };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_LIMITS = { cpus: 1, memory: ByteSize.mebibytes(512) } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Target = Data.taggedEnum<Target>();
const Storage = Schema.Struct(Struct.Record(['server', 'within', 'origin', 'region', 'user', 'key'], Schema.NonEmptyString));

// --- [TABLES] --------------------------------------------------------------------------

const DEPLOYMENTS: Record.ReadonlyRecord<string, Deployment> = {
    portfolio: { targets: [Target.Cloudflare()], limits: { cpus: 1, memory: ByteSize.gibibytes(1) } },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveBundleRoot = Effect.fnUntraced(function* (node: ProjectGraphProjectNode) {
    const { buildTargetName } = manifest.nx.metadata.pulumi.hosts;
    const project = node.name;
    const outputs = yield* Effect.try({
        try: () => getOutputsForTargetAndConfiguration({ project, target: buildTargetName }, {}, node),
        catch: (cause) => new Cause.UnknownError(cause, `${project} states no ${buildTargetName} outputs`),
    });
    const firstOutput = yield* Effect.fromOption(Array.head(outputs), () => new Cause.NoSuchElementError(`${project} ${buildTargetName} declares no output`));
    const { resolveConfig } = yield* Effect.tryPromise({
        try: () => import('vite'),
        catch: (cause) => new Cause.UnknownError(cause, 'vite does not load'),
    });
    const { root, build, environments } = yield* Effect.tryPromise({
        try: () =>
            resolveConfig({ root: join(workspaceRoot, node.data.root), logLevel: 'silent' }, 'build', 'production', 'production', false, undefined, (plugins) => {
                plugins.splice(0, plugins.length, ...plugins.map(Struct.omit(['configResolved'])));
            }),
        catch: (cause) => new Cause.UnknownError(cause, `${project} holds no Vite config that resolves`),
    });
    const server = yield* Effect.fromOption(Record.get(environments, WebApp.bundle.environment), () => new Cause.NoSuchElementError(`${project} builds no ${WebApp.bundle.environment} environment`));
    const baseOutDir = resolve(root, build.outDir);
    const serverOutDir = resolve(root, server.build.outDir);
    const subpath = relative(baseOutDir, serverOutDir);
    if (subpath === '' || subpath.startsWith('..') || isAbsolute(subpath)) {
        return serverOutDir;
    }
    const suffix = `${sep}${subpath}`;
    const matched = outputs.find((entry) => entry === subpath || resolve(workspaceRoot, entry).endsWith(suffix));
    return matched === undefined ? resolve(workspaceRoot, firstOutput, subpath) : resolve(workspaceRoot, matched);
});
const containerStack = ({ app, limits, node, environment, host, owner }: { readonly app: WebApp; readonly limits: Deployment['limits']; readonly node: ProjectGraphProjectNode; readonly environment: keyof typeof WebApp.environments; readonly host: string; readonly owner: Option.Option<string> }) => ({
    stackName: `${app.resourceName(environment)}.${host}`,
    program: Effect.gen(function* () {
        const port = 8080;
        const name = app.resourceName(environment);
        const bundle = yield* resolveBundleRoot(node);
        const projected = yield* planContainer({ app, environment, port, bundle });
        const hub = yield* Config.option(
            Config.all({
                DOCKERHUB_USERNAME: Config.NonEmptyString('DOCKERHUB_USERNAME'),
                DOCKERHUB_TOKEN: Config.NonEmptyString('DOCKERHUB_TOKEN'),
            }),
        );
        const reference = new StackReference(`${getOrganization()}/${getProject()}/${host}`);
        const machine = Machine.on(host, Option.some(reference.requireOutput('network')), Option.getOrUndefined(hub));
        const hasAccess = Array.isReadonlyArrayNonEmpty(app.access.allowedEmails);
        const identityEnv = yield* hasAccess ? Effect.orDie(Identity.encodeEnv({ _tag: 'ForwardAuth', ...Machine.forwarded, logout: `https://${Machine.guard}.${machine.zone}/logout` }, owner.pipe(Option.map(Array.of), Option.getOrUndefined))) : Effect.succeed({});
        const bucketEnv = Record.isEmptyRecord(projected.buckets)
            ? {}
            : (() => {
                  const storage = reference.requireOutput('storage').apply(Schema.decodeUnknownPromise(Storage));
                  return { ...bucketed(name, storage, projected.buckets), S3_PUBLIC_ENDPOINT_URL: storage.origin };
              })();
        const { address, named, labels } = machine.routed(name, port, {
            [`traefik.http.services.${name}.loadbalancer.healthcheck.path`]: projected.readiness.path,
            ...(hasAccess ? { [`traefik.http.routers.${name}.middlewares`]: Machine.guard } : {}),
        });
        const serving = machine.contained(
            name,
            projected.readiness.command,
            {
                image: machine.imaged(name, projected.image.dockerfile, { context: projected.image.context }),
                init: true,
                envs: all({
                    ...Record.map(projected.env, (value) => (Redacted.isRedacted(value) ? value.pipe(Redacted.value, (raw) => secret(raw)) : value)),
                    ...bucketEnv,
                    ...identityEnv,
                }).apply(Record.collect((variable, value) => `${variable}=${value}`)),
                cpus: `${limits.cpus}`,
                memory: Math.ceil(ByteSize.toUnit(limits.memory, 'MiB')),
                mounts: projected.volumes.map(({ name: volume, target, protect }) => ({ type: 'volume', source: machine.kept(volume, { protect }), target })),
                labels,
            },
            { dependsOn: named },
        );
        return { url: serving.id.apply(() => `https://${address}`) };
    }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const hostingStacks = Effect.fnUntraced(function* (node: ProjectGraphProjectNode, released: Option.Option<{ readonly production: boolean; readonly rows: Record.ReadonlyRecord<string, string> }>) {
    const config = join(node.data.root, manifest.nx.metadata.pulumi.hosts.config);
    const app = yield* Effect.tryPromise({ try: () => import(pathToFileURL(join(workspaceRoot, config)).href), catch: (cause) => new Cause.UnknownError(cause, `Cannot load ${config}`) }).pipe(
        Effect.map(Struct.get('default')),
        Effect.filterOrFail(
            (declared): declared is WebApp => declared instanceof WebApp,
            (declared) => new Cause.UnknownError(declared, `${config} exports no WebApp by default`),
        ),
    );
    const deployment = Option.getOrElse(Record.get(DEPLOYMENTS, app.name), (): Deployment => ({ targets: [], limits: DEFAULT_LIMITS }));
    return yield* Option.match(released, {
        onNone: () => Effect.succeed([containerStack({ app, limits: deployment.limits, node, environment: 'preview', host: local.host, owner: Option.some(local.owner) })]),
        onSome: ({ production, rows }) => {
            const environment = production ? 'production' : 'preview';
            const configLayer = ConfigProvider.layerAdd(ConfigProvider.fromUnknown(rows), { asPrimary: true });
            const apps = Record.filter(hosts, ({ roles }) => roles.some(Role.$is('Apps')));
            const appHostNames = Array.match(Record.keys(apps), { onEmpty: () => 'none', onNonEmpty: (names) => names.join(', ') });
            return Effect.forEach(
                deployment.targets,
                Target.$match({
                    Cloudflare: () =>
                        Effect.succeed({
                            stackName: `${app.resourceName(environment)}.cloudflare`,
                            program: deployCloudflare({ app, environment, root: join(workspaceRoot, node.data.root) }).pipe(Effect.provide(configLayer)),
                        }),
                    Container: ({ host }) =>
                        Record.has(apps, host)
                            ? Effect.succeed({
                                  ...containerStack({ app, limits: deployment.limits, node, environment, host, owner: Option.none() }),
                                  program: containerStack({ app, limits: deployment.limits, node, environment, host, owner: Option.none() }).program.pipe(Effect.provide(configLayer)),
                              })
                            : new Cause.NoSuchElementError(`${app.name} deploys to ${host}, machines with role Apps are ${appHostNames}`),
                }),
            );
        },
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hostingStacks };
