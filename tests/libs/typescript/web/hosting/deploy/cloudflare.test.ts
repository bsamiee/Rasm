import { join } from 'node:path';
import { type BuildOutputWorker, cleanBuildOutputDir, getWorkerBundleDir, writeRootConfig, writeWorkerConfig } from '@cloudflare/build-output-utils';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { output, type ResourceTransformationArgs, runtime } from '@pulumi/pulumi';
import { App } from '@rasm/web-hosting/app';
import { deployCloudflare } from '@rasm/web-hosting/deploy/cloudflare.node';
import { Array, ConfigProvider, Deferred, Duration, Effect, FileSystem, MutableRef, type Path, Record, Schema, Struct } from 'effect';
import { FetchHttpClient } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

const Modules = Schema.Array(Schema.Struct({ name: Schema.String, contentFile: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMigrations = Schema.decodeUnknownEffect(Schema.Tuple([Schema.Struct({ newState: Schema.Tuple([Schema.Struct({ inputs: Schema.Struct({ modules: Modules }) })]) })]));

const decodeProps = Schema.decodeUnknownEffect(
    Schema.Struct({
        workerId: Schema.optional(Schema.String),
        queueId: Schema.optional(Schema.String),
        bindings: Schema.optional(Schema.Array(Schema.StructWithRest(Schema.Struct({ name: Schema.String }), [Schema.Record(Schema.String, Schema.Unknown)]))),
        modules: Schema.optional(Modules),
        rules: Schema.optional(Schema.Array(Schema.Record(Schema.String, Schema.Unknown))),
    }),
);

// --- [FIXTURES] ------------------------------------------------------------------------

const app = App.make({
    name: 'drawings',
    env: {
        INDEX: App.Binding.Sqlite(),
        SHEETS: App.Binding.Bucket({ abortMultipartUpload: Duration.days(1), expire: { production: { 'drafts/': Duration.days(30) }, preview: { '': Duration.days(1) } }, lock: { 'issued/': Duration.infinity }, notify: { uploads: [{ actions: ['PutObject'], suffix: '.pdf' }] } }),
        NOTES: App.Binding.Kv(),
        SIGNING_KEY: App.Binding.Secret(),
    },
});

const env = { INDEX: { type: 'd1', name: 'drawings-index' }, SHEETS: { type: 'r2', name: 'drawings-sheets' }, NOTES: { type: 'kv' }, SIGNING_KEY: { type: 'secret' } } satisfies BuildOutputWorker['config']['env'];

const folder = FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped());

const build = Effect.fnUntraced(function* (root: string, { bindings = env, modules = { 'index.js': 'export default {};' } }: { readonly bindings?: BuildOutputWorker['config']['env']; readonly modules?: Readonly<Record<string, string>> } = {}) {
    const files = yield* FileSystem.FileSystem;
    yield* Effect.promise(() => cleanBuildOutputDir(root));
    yield* Effect.promise(() => writeRootConfig({ root, buildContext: { isPreview: false, mode: 'production' } }));
    yield* Effect.promise(() => writeWorkerConfig({ root, config: { name: 'drawings', compatibilityDate: '2026-11-27', triggers: [{ type: 'queue', name: 'uploads' }], env: bindings }, manifest: { type: 'complete', mainModule: 'index.js', modules: Record.map(modules, () => ({ type: 'esm' as const })) } }));
    yield* files.makeDirectory(getWorkerBundleDir(root), { recursive: true });
    yield* Effect.forEach(Record.toEntries(modules), ([name, text]) => files.writeFileString(join(getWorkerBundleDir(root), name), text), { discard: true });
});

const deploy = Effect.fnUntraced(
    function* (root: string, environment: keyof typeof App.environments, registered: MutableRef.MutableRef<readonly ResourceTransformationArgs[]> = MutableRef.make<readonly ResourceTransformationArgs[]>([])) {
        yield* Effect.promise(() =>
            runtime.setMocks({
                newResource: ({ name, inputs }: { readonly name: string; readonly inputs: Readonly<Record<string, unknown>> }) => ({ id: `${name}-id`, state: { jurisdiction: 'default', ...inputs, queueId: `${name}-id`, value: 'token', subdomain: { enabled: true, url: `https://${name}.example.workers.dev` } } }),
                call: ({ inputs }: { readonly inputs: Readonly<Record<string, unknown>> }) => ({ ...inputs, results: [{ id: 'write', name: 'Workers R2 Storage Bucket Item Write' }] }),
            }),
        );
        const context = yield* Effect.context<FileSystem.FileSystem | Path.Path>();
        const register = (resource: ResourceTransformationArgs): undefined => {
            MutableRef.update(registered, Array.append(resource));
        };
        const program = deployCloudflare({ app, environment, root, options: { transformations: [register] } });
        const deployed = yield* Deferred.make<Effect.Success<typeof program>, Effect.Error<typeof program>>();
        yield* Effect.promise(() => runtime.runInPulumiStack(() => program.pipe(Deferred.into(deployed), Effect.as({}), Effect.runPromiseWith(context))));
        yield* Deferred.await(deployed);
        return yield* Effect.forEach(MutableRef.get(registered), ({ type, name, opts, props }) =>
            Effect.callback<unknown>((resume) => {
                output(props).apply((resolved) => resume(Effect.succeed(resolved)));
            }).pipe(
                Effect.flatMap(decodeProps),
                Effect.map((decoded) => ({ type, name, opts, props: decoded })),
            ),
        );
    },
    Effect.provide([ConfigProvider.layer(ConfigProvider.fromUnknown({ CLOUDFLARE_ACCOUNT_ID: 'account', CLOUDFLARE_API_TOKEN: 'token', SIGNING_KEY: 'signing' })), layer]),
);

const findVersion = (resources: Effect.Success<ReturnType<typeof deploy>>) => Effect.fromOption(Array.findFirst(resources, ({ type }) => type.endsWith(':WorkerVersion')));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('deployCloudflare', (methods) => {
    methods.effect.each([
        { environment: 'production' as const, suffix: '', protect: true, prefix: 'drafts/', maxAge: 2_592_000 },
        { environment: 'preview' as const, suffix: '-preview', protect: false, prefix: '', maxAge: 86_400 },
    ])(
        'binds a Worker to the stores of $environment alone, which it protects from deletion: $protect',
        Effect.fnUntraced(function* ({ environment, suffix, protect, prefix, maxAge }) {
            const root = yield* folder;
            yield* build(root);
            const resources = yield* deploy(root, environment);
            const find = (type: string) => resources.filter((resource) => resource.type.endsWith(`:${type}`));
            const rules = (type: string) => find(type).flatMap(({ props }) => props.rules ?? []);
            assert.deepStrictEqual(
                ['D1Database', 'R2Bucket', 'WorkersKvNamespace'].flatMap((type) => find(type).map(({ name, opts }) => [name, opts.protect])),
                ['index', 'sheets', 'notes'].map((store) => [`drawings-${store}${suffix}`, protect]),
            );
            assert.containSubset(
                Record.fromIterableWith(
                    find('WorkerVersion').flatMap(({ props }) => props.bindings ?? []),
                    ({ name, ...binding }) => [name, binding],
                ),
                { APP_ENVIRONMENT: { text: environment }, INDEX: { id: `drawings-index${suffix}-id` }, SHEETS: { bucketName: `drawings-sheets${suffix}` }, NOTES: { namespaceId: `drawings-notes${suffix}-id` }, SIGNING_KEY: { type: 'secret_text', text: 'signing' } },
            );
            assert.deepStrictEqual(
                ['QueueConsumer', 'R2BucketEventNotification'].flatMap((type) => find(type).map(({ props }) => props.queueId)),
                [`uploads${suffix}-id`, `uploads${suffix}-id`],
            );
            assert.deepStrictEqual(
                rules('R2BucketLifecycle').filter(({ id }) => id !== 'abort'),
                [{ id: `expire ${prefix}*`, enabled: true, conditions: { prefix }, deleteObjectsTransition: { condition: { type: 'Age', maxAge } } }],
            );
            assert.deepStrictEqual(rules('R2BucketLock'), [{ id: 'lock issued/*', enabled: true, prefix: 'issued/', condition: { type: 'Indefinite' } }]);
        }),
    );

    methods.effect.each([
        { fault: 'a binding the provider cannot upload', bindings: { ...env, CLIPS: { type: 'stream' as const } }, failure: { reason: { _tag: 'Unsupported', fields: ['env.CLIPS=stream'] }, subject: 'drawings' } },
        { fault: 'a bucket the build binds nowhere', bindings: Struct.omit(env, ['SHEETS']), failure: { reason: { _tag: 'Invalid' }, subject: 'drawings (drawings-sheets (SHEETS))' } },
        { fault: 'buckets in two jurisdictions', bindings: { ...env, SCANS: { type: 'r2' as const, name: 'drawings-scans', jurisdiction: 'eu' } }, failure: { reason: { _tag: 'Invalid' }, subject: 'drawings.r2.jurisdiction' } },
    ])(
        'creates nothing for an app with $fault',
        Effect.fnUntraced(function* ({ bindings, failure }) {
            const root = yield* folder;
            yield* build(root, { bindings });
            const registered = MutableRef.make<readonly ResourceTransformationArgs[]>([]);
            assert.containSubset(yield* Effect.flip(deploy(root, 'production', registered)), failure);
            assert.deepStrictEqual(Array.map(MutableRef.get(registered), Struct.get('type')), []);
        }),
    );

    methods.effect(
        'names the missing build of an app nobody built',
        Effect.fnUntraced(function* () {
            const root = yield* folder;
            assert.containSubset(yield* Effect.flip(deploy(root, 'preview')), { reason: { _tag: 'Missing' }, subject: root });
        }),
    );

    methods.effect.each([
        { version: 'still holds', status: 200, moduleNames: ['index.js', 'sheet.js'] },
        { version: 'no longer holds', status: 404, moduleNames: ['index.js'] },
    ])(
        'reads the state of a deploy from another folder as its own, with a module Cloudflare $version',
        Effect.fnUntraced(function* ({ status, moduleNames }) {
            const [earlier, root] = yield* Effect.all([folder, folder]);
            yield* build(earlier, { modules: { 'index.js': 'export default {};', 'sheet.js': 'earlier' } });
            const { props } = yield* findVersion(yield* deploy(earlier, 'production'));
            const state = Struct.pick(props, ['workerId', 'modules']);
            yield* build(root);
            const { opts } = yield* deploy(root, 'production').pipe(
                Effect.flatMap(findVersion),
                Effect.provideService(FetchHttpClient.Fetch, () => Promise.resolve(status === 404 ? new Response(null, { status }) : Response.json({ result: { modules: [{ name: 'sheet.js', content_base64: btoa('earlier') }] } }))),
            );
            const migrated = yield* Effect.forEach(opts.stateMigrations ?? [], (migrate) => Effect.promise(async () => migrate({ urn: 'urn', oldState: [{ id: 'version', inputs: state, outputs: state }] })));
            const [
                {
                    newState: [{ inputs }],
                },
            ] = yield* decodeMigrations(migrated);
            const { modules } = inputs;
            const texts = yield* Effect.forEach(modules, ({ contentFile }) => FileSystem.FileSystem.use((files) => files.readFileString(contentFile)));
            assert.deepStrictEqual(
                modules.map(({ name, contentFile }) => [name, contentFile.startsWith(root)]),
                moduleNames.map((name) => [name, true]),
            );
            assert.deepStrictEqual(texts, ['export default {};', 'earlier'].slice(0, moduleNames.length));
        }),
    );
});
