import { R2Bucket } from '@pulumi/cloudflare';
import { Container, type ContainerArgs, Volume } from '@pulumi/docker';
import dockerBuild from '@pulumi/docker-build';
import { all, ComponentResource, type ComponentResourceOptions, secret } from '@pulumi/pulumi';
import { Array, ByteSize, Config, Duration, Effect, Record, Redacted, Struct, UndefinedOr } from 'effect';
import { Identity } from '#/auth/identity';
import { containerSpec } from '#/deploy/container-spec.node';
import { createR2BucketRules } from '#/deploy/create-r2-bucket-rules.node';
import { createR2Credentials } from '#/deploy/create-r2-credentials.node';
import { HostingError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const deployDocker = Effect.fn('deployDocker')(function* ({
    build,
    container = {},
    identity,
    options,
    ...specOptions
}: Parameters<typeof containerSpec>[0] & {
    readonly build?: Partial<Omit<dockerBuild.ImageArgs, 'context' | 'dockerfile'>>;
    readonly container?: Omit<ContainerArgs, 'image' | 'mounts' | 'name'>;
    readonly identity?: { readonly provider: Parameters<typeof Identity.encodeEnv>[0]; readonly allowedEmails?: readonly string[] };
    readonly options?: ComponentResourceOptions;
}) {
    const { app, environment, bucketScope } = specOptions;
    const name = app.resourceName(environment);
    const { image, env, volumes, buckets } = yield* containerSpec(specOptions);
    const access = yield* UndefinedOr.match(app.access, {
        onUndefined: () => Effect.succeed({}),
        onDefined: () =>
            Effect.fromNullishOr(identity).pipe(
                Effect.flatMap(({ provider, allowedEmails }) => Identity.encodeEnv(provider, allowedEmails)),
                Effect.mapError(HostingError.from({ _tag: 'Invalid' }, `${name}.access`)),
            ),
    });
    const parent = new ComponentResource('web-hosting:deploy:Docker', name, {}, options);
    const objectStorage = yield* Array.match(Record.toEntries(buckets), {
        onEmpty: () => Effect.succeed({ env: {}, dependsOn: [] }),
        onNonEmpty: Effect.fnUntraced(function* (entries) {
            const accountId = yield* Config.NonEmptyString('CLOUDFLARE_ACCOUNT_ID');
            const stores = Array.map(entries, ([bucketName, { protect, ...rules }]) => {
                const bucket = new R2Bucket(bucketName, { accountId, name: bucketName, forceDestroy: !protect }, { parent, protect });
                return { bucket, rules: createR2BucketRules(bucketName, bucket, rules, { parent }) };
            });
            const { variables, secrets } = createR2Credentials(name, { buckets: Array.map(stores, Struct.get('bucket')), access: ['Write'], title: [name, ...Array.fromNullishOr(bucketScope)].join('-') }, { parent });
            return { env: { ...variables, ...secrets }, dependsOn: stores.flatMap(Struct.get('rules')) };
        }),
    });
    return new Container(
        name,
        {
            init: true,
            restart: 'unless-stopped',
            wait: true,
            destroyGraceSeconds: Math.ceil(Duration.toSeconds(app.gracefulShutdownTimeout) * 2),
            ...UndefinedOr.map(app.limits, ({ cpus, memory }) => ({ cpus: `${cpus}`, memory: Math.ceil(ByteSize.toUnit(memory, 'MiB')) })),
            ...container,
            name,
            image: new dockerBuild.Image(name, { builder: { name: 'default' }, dockerfile: { inline: image.dockerfile }, context: image.context, tags: [name], push: false, load: true, buildOnPreview: false, ...build }, { parent }).digest,
            envs: all([container.envs, all({ ...Record.map(env, (value) => (Redacted.isRedacted(value) ? secret(Redacted.value(value)) : value)), ...objectStorage.env, ...access })]).apply(([containerVariables = [], appVariables]) => [
                ...containerVariables,
                ...Record.collect(appVariables, (variable, value) => `${variable}=${value}`),
            ]),
            mounts: volumes.map(({ name: volume, target, protect }) => ({ type: 'volume', source: new Volume(volume, { name: volume }, { parent, protect }).name, target })),
        },
        { parent, dependsOn: objectStorage.dependsOn },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { deployDocker };
