import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { getOutputsForTargetAndConfiguration, type ProjectGraphProjectNode, workspaceRoot } from '@nx/devkit';
import { all, getOrganization, getProject, secret, StackReference } from '@pulumi/pulumi';
import { WebApp } from '@rasm/web-hosting/app';
import { deployCloudflare } from '@rasm/web-hosting/deploy/cloudflare';
import { deployMachine } from '@rasm/web-hosting/deploy/machine';
import { Identity } from '@rasm/web-hosting/identity';
import { Array, ByteSize, Cause, ConfigProvider, Effect, Option, Record, Redacted, Schema, Struct } from 'effect';
import type { Plugin } from 'vite';
import manifest from '#/package.json' with { type: 'json' };
import { bucketed, hosts, local, Machine, Role } from '#/platform-stack';

// --- [MODELS] --------------------------------------------------------------------------

const Storage = Schema.Struct(Struct.Record(['server', 'within', 'origin', 'region', 'user', 'key'], Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

const stripResolvedHook = (plugins: Plugin[]) => {
    plugins.splice(0, plugins.length, ...plugins.map(Struct.omit<Plugin, ['configResolved']>(['configResolved'])));
};
const resolveBundleRoot = Effect.fnUntraced(function* (node: ProjectGraphProjectNode, buildTargetName: string) {
    const project = node.name;
    const [outputs, { resolveConfig }] = yield* Effect.all([
        Effect.try({ try: () => getOutputsForTargetAndConfiguration({ project, target: buildTargetName }, {}, node), catch: (cause) => new Cause.UnknownError(cause, `${project} states no ${buildTargetName} outputs`) }),
        Effect.tryPromise({ try: () => import('vite'), catch: (cause) => new Cause.UnknownError(cause, 'vite does not load') }),
    ]);
    const outDir = yield* Effect.fromOption(Array.head(outputs), () => new Cause.NoSuchElementError(`${project} ${buildTargetName} declares no output`));
    const { root, environments } = yield* Effect.tryPromise({
        try: () => resolveConfig({ root: join(workspaceRoot, node.data.root), logLevel: 'silent', build: { outDir: join(workspaceRoot, outDir) } }, 'build', 'production', 'production', false, undefined, stripResolvedHook),
        catch: (cause) => new Cause.UnknownError(cause, `${project} holds no Vite config that resolves`),
    });
    const server = yield* Effect.fromOption(Record.get(environments, WebApp.bundle.environment), () => new Cause.NoSuchElementError(`${project} builds no ${WebApp.bundle.environment} environment`));
    return resolve(root, server.build.outDir);
});
const runMachineStack = Effect.fnUntraced(function* (
    app: WebApp,
    node: ProjectGraphProjectNode,
    buildTargetName: string,
    mode: keyof typeof WebApp.modes,
    host: string,
    owner: Option.Option<string>,
) {
    const port = 8080;
    const name = app.resource(mode);
    const reference = new StackReference(`${getOrganization()}/${getProject()}/${host}`);
    const machine = Machine.on(host, Option.some(reference.requireOutput('network')));
    const storage = reference.requireOutput('storage').apply(Schema.decodeUnknownPromise(Storage));
    const bundle = yield* resolveBundleRoot(node, buildTargetName);
    const [projected, identityEnv] = yield* Effect.all([
        deployMachine({ app, mode, port, bundle }),
        Effect.orDie(Identity.env({ _tag: 'Forwarded', ...Machine.forwarded, logout: `https://${Machine.guard}.${machine.zone}/logout` }, Option.getOrUndefined(Option.map(owner, Array.of)))),
    ]);
    const { address, named, labels } = machine.routed(name, port, { [`traefik.http.routers.${name}.middlewares`]: Machine.guard });
    const serving = machine.contained(
        name,
        projected.healthcheck,
        {
            image: machine.imaged(name, projected.image.dockerfile, { context: projected.image.context }),
            envs: all({
                ...Record.map(projected.env, (value) => (Redacted.isRedacted(value) ? value.pipe(Redacted.value, (raw) => secret(raw)) : value)),
                ...(Record.isEmptyRecord(projected.buckets) ? {} : { ...bucketed(name, storage, projected.buckets), S3_PUBLIC_ENDPOINT_URL: storage.origin }),
                ...identityEnv,
            }).apply(Record.collect((variable, value) => `${variable}=${value}`)),
            cpus: `${app.limits.cpus}`,
            memory: Math.ceil(ByteSize.toUnit(app.limits.memory, 'MiB')),
            mounts: projected.volumes.map(({ name: volume, target, kept }) => ({ type: 'volume', source: machine.kept(volume, { protect: kept }), target })),
            labels,
        },
        { dependsOn: named },
    );
    return { url: serving.id.apply(() => `https://${address}`) };
});
const buildMachineStack = (app: WebApp, node: ProjectGraphProjectNode, buildTargetName: string, mode: keyof typeof WebApp.modes, host: string, owner: Option.Option<string>, layer: ConfigProvider.ConfigProvider) => ({
    stackName: `${app.resource(mode)}.${host}`,
    program: runMachineStack(app, node, buildTargetName, mode, host, owner).pipe(Effect.provide(ConfigProvider.layerAdd(layer, { asPrimary: true }))),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const hostingStacks = Effect.fnUntraced(function* (node: ProjectGraphProjectNode, released: Option.Option<{ readonly production: boolean; readonly rows: Record.ReadonlyRecord<string, string> }>) {
    const { config: file, buildTargetName } = manifest.nx.metadata.pulumi.hosts;
    const config = join(node.data.root, file);
    const app = yield* Effect.tryPromise({ try: () => import(pathToFileURL(join(workspaceRoot, config)).href), catch: (cause) => new Cause.UnknownError(cause, `Cannot load ${config}`) }).pipe(
        Effect.map(Struct.get('default')),
        Effect.filterOrFail(
            (declared): declared is WebApp => declared instanceof WebApp,
            (declared) => new Cause.UnknownError(declared, `${config} exports no WebApp by default`),
        ),
    );
    const provider = ConfigProvider.fromUnknown(Option.match(released, { onNone: () => ({}), onSome: Struct.get('rows') }));
    const mode = Option.exists(released, Struct.get('production')) ? 'production' : 'disposable';
    if (Option.isNone(released)) {
        return [buildMachineStack(app, node, buildTargetName, mode, local.host, Option.some(local.owner), provider)];
    }
    const apps = Record.filter(hosts, ({ roles }) => roles.some(Role.$is('Apps')));
    return yield* Effect.forEach(
        app.targets,
        WebApp.Target.$match({
            Cloudflare: () =>
                Effect.succeed({
                    stackName: `${app.resource(mode)}.cloudflare`,
                    program: deployCloudflare({ app, mode, root: join(workspaceRoot, node.data.root) }).pipe(Effect.provide(ConfigProvider.layerAdd(provider, { asPrimary: true }))),
                }),
            Machine: ({ host }) =>
                Record.has(apps, host)
                    ? Effect.succeed(buildMachineStack(app, node, buildTargetName, mode, host, Option.none(), provider))
                    : Effect.fail(new Cause.NoSuchElementError(`${app.name} deploys to ${host}, machines with role Apps are ${Record.keys(apps).join(', ')}`)),
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hostingStacks };
