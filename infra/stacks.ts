#!/usr/bin/env node
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { workspaceRoot } from '@nx/devkit';
import { automation } from '@pulumi/pulumi';
import { ReasonError } from '@rasm/errors/reason';
import { run } from '@rasm/process/child/run';
import { Config, ConfigProvider, Effect, Exit, FileSystem, MutableRef, Option, Record, Schema, Struct } from 'effect';
import { Argument, Command, Flag } from 'effect/cli';
import { readNxJson } from 'nx/src/config/nx-json';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { DockerHost } from '#/docker-host';
import settings from '#/Pulumi.json' with { type: 'json' };

// --- [VALUES] --------------------------------------------------------------------------

const stackPage = { page: Option.some(''), outputs: Record.empty<string, automation.OutputValue>() };

// --- [TYPES] ---------------------------------------------------------------------------

const PackageManifest = Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, description: Schema.NonEmptyString, repository: Schema.Struct({ url: Schema.TemplateLiteralParser(['git+https://github.com/', Schema.NonEmptyString, '/', Schema.NonEmptyString, '.git']) }) }));

class StackError extends ReasonError.tagged<StackError>()('StackError', { Failed: { operation: Schema.String, step: Schema.Literals(['open', 'run']) } }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const operations = {
    up: (stack: automation.Stack, options: automation.UpOptions) => stack.up({ ...options, runProgram: true }).then(({ summary, outputs }) => ({ page: Option.some(`/updates/${summary.version}`), outputs: Record.filter(outputs, ({ secret }) => !secret) })),
    preview: (stack: automation.Stack, options: automation.PreviewOptions) => stack.preview({ ...options, runProgram: true, diff: true }).then(() => stackPage),
    destroy: (stack: automation.Stack, options: automation.DestroyOptions) => {
        const remove = (options.exclude?.length ?? 0) === 0;
        return stack.destroy({ ...options, remove }).then(({ summary }) => ({ ...stackPage, page: remove ? Option.none<string>() : Option.some(`/updates/${summary.version}`) }));
    },
};

// --- [CODECS]

const decodePackageManifest = Schema.decodeEffect(PackageManifest);
const decodeSecrets = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.String)));
const decodeDeployTokens = Schema.decodeUnknownEffect(Schema.Struct(Struct.Record(['DOPPLER_IAC_TOKEN', 'PULUMI_ACCESS_TOKEN'], Schema.NonEmptyString)));
const decodeHead = Schema.decodeUnknownEffect(Schema.Tuple([Schema.NonEmptyString, Schema.NonEmptyString]));
const decodeRevision = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ nodes: Schema.Struct({ platform: Schema.Struct({ locked: Schema.Struct({ rev: Schema.NonEmptyString }) }) }) })));
const encodeStackResult = Schema.encodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            project: Schema.NonEmptyString,
            stack: Schema.NonEmptyString,
            checkout: Schema.NonEmptyString,
            platform: Schema.NonEmptyString,
            operation: Schema.Literals(Struct.keys(operations)),
            result: Schema.Literals(['succeeded', 'failed']),
            summary: Schema.OptionFromOptionalKey(Schema.Unknown),
            url: Schema.OptionFromOptionalKey(Schema.String),
            outputs: Schema.Record(Schema.String, Schema.Unknown),
        }),
    ),
);

// --- [CHECKOUT]

const readPackageManifest = FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, 'package.json'))).pipe(Effect.flatMap(decodePackageManifest));
const checkout = Effect.gen(function* () {
    const { stdout } = yield* run(['git', 'rev-parse', 'HEAD', '--symbolic-full-name', 'HEAD'], { cwd: workspaceRoot });
    const [revision, head] = yield* decodeHead(stdout.trim().split('\n'));
    const { sha, ref } = yield* Config.all(Record.map({ sha: 'GITHUB_SHA', ref: 'GITHUB_REF' }, (name) => Config.String(name).pipe(Config.withDefault(''))));
    return { revision, ref: head === 'HEAD' && sha === revision ? ref : head };
});
const platform = FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, 'flake.lock'))).pipe(
    Effect.flatMap(decodeRevision),
    Effect.map(({ nodes }) => nodes.platform.locked.rev),
);
const localBackend = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const stateHome = yield* Config.NonEmptyString('XDG_STATE_HOME').pipe(Config.withDefault(join(homedir(), '.local', 'state')));
    const backend = join(stateHome, 'pulumi');
    yield* fs.makeDirectory(backend, { recursive: true });
    return { PULUMI_BACKEND_URL: pathToFileURL(backend).href, PULUMI_CONFIG_PASSPHRASE: '', PULUMI_DIY_BACKEND_DISABLE_CHECKPOINT_BACKUPS: 'true' };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const stacks = Command.make(
    'stacks',
    {
        action: Argument.Literals('action', ['install', 'deploy']),
        operation: Flag.Literals('operation', Struct.keys(operations)).pipe(Flag.withDefault('up')),
        exclude: Flag.String('exclude').pipe(Flag.atLeast(0)),
        hosting: Flag.Path('hosting', { pathType: 'file', mustExist: true }).pipe(Flag.atLeast(0)),
        appConfig: Flag.Path('app-config', { pathType: 'file', mustExist: true }).pipe(Flag.optional),
    },
    Effect.fnUntraced(function* ({ action, operation, appConfig, hosting, exclude }) {
        const isDeploy = action === 'deploy';
        const [{ name, description, repository }, secrets, project, runner, { revision, ref }, locked] = yield* Effect.all(
            [
                readPackageManifest,
                Effect.flatMap(run(['doppler', 'secrets', 'download', '--no-file', '--format', 'json', '--config', isDeploy ? 'deploy' : 'dev']), ({ stdout }) => decodeSecrets(stdout)),
                Config.NonEmptyString('NX_TASK_TARGET_PROJECT'),
                Config.option(Config.NonEmptyString('RUNNER_TEMP')),
                checkout,
                platform,
            ],
            { concurrency: 'unbounded' },
        );
        const localDomain = `${name}.localhost`;
        const [, organization, , repositoryName] = repository.url;
        const namespace = `${organization}/${settings.name}`;
        const infrastructure = `${namespace}/${name}`;
        const site = isDeploy ? undefined : yield* DockerHost.site(localDomain);
        const shared = site === undefined || site.engine !== null;
        const selected = yield* Option.match(appConfig, {
            onNone: () =>
                site === undefined
                    ? Effect.map(
                          Effect.promise(() => import('#/cloud')),
                          ({ createCloudResources }) => ({ stackName: name, program: createCloudResources({ description, owner: organization, name: repositoryName, project: name, hosting, localDomain }) }),
                      )
                    : Effect.succeed(DockerHost.stack(site)),
            onSome: Effect.fnUntraced(function* (file) {
                const { Hosting } = yield* Effect.promise(() => import('#/hosting'));
                const app = yield* Hosting.load(resolve(file));
                const production = `refs/heads/${getBaseRef(readNxJson(workspaceRoot)).replace(/^origin\//v, '')}`;
                return yield* site === undefined ? Effect.succeed(app.cloudflareStack(ref === production ? 'production' : 'preview', infrastructure)) : app.containerStack(site);
            }),
        });
        const { stackName, program } = selected;
        const qualified = shared ? `${namespace}/${stackName}` : stackName;
        const backend = shared ? Effect.succeed(secrets) : localBackend;
        const envVars = yield* isDeploy ? Effect.map(decodeDeployTokens(secrets), ({ DOPPLER_IAC_TOKEN }) => ({ ...secrets, DOPPLER_TOKEN: DOPPLER_IAC_TOKEN })) : backend;
        const services = yield* Effect.context<Effect.Services<typeof program>>().pipe(Effect.provide(ConfigProvider.layerAdd(ConfigProvider.fromUnknown(secrets), { asPrimary: true })));
        const open = <A>(call: () => Promise<A>) => Effect.tryPromise({ try: call, catch: StackError.from({ _tag: 'Failed', operation, step: 'open' }, stackName) });
        const workspace = yield* open(() => automation.LocalWorkspace.create({ workDir: import.meta.dirname, envVars, program: () => Effect.runPromiseWith(services)<Record.ReadonlyRecord<string, unknown>, Effect.Error<typeof program>>(program) }));
        const [stack, account] = yield* Effect.all([open(() => (operation === 'up' ? automation.Stack.createOrSelect : automation.Stack.select)(qualified, workspace)), Effect.option(open(() => workspace.whoAmI()))], { concurrency: 'unbounded' });
        const summary = MutableRef.make(Option.none<automation.SummaryEvent>());
        const fs = yield* FileSystem.FileSystem;
        const record = Option.map(runner, (temporary) => join(temporary, 'stacks', `${stackName}.ndjson`));
        const isRefreshed = yield* Option.match(record, { onNone: () => Effect.succeed(false), onSome: (file) => fs.exists(file) });
        yield* Effect.tryPromise({
            try: (signal: AbortSignal) =>
                operations[operation](stack, {
                    exclude: [...exclude],
                    onOutput: (out: string) => {
                        process.stdout.write(out);
                    },
                    onError: (err: string) => {
                        process.stderr.write(err);
                    },
                    onEvent: ({ summaryEvent }) => {
                        MutableRef.update(summary, (seen) => Option.orElse(Option.fromUndefinedOr(summaryEvent), () => seen));
                    },
                    refresh: isDeploy && !isRefreshed,
                    signal,
                }),
            catch: StackError.from({ _tag: 'Failed', operation, step: 'run' }, stackName),
        }).pipe(
            Effect.filterOrFail(
                () => !summary.pipe(MutableRef.get, Option.exists(Struct.get('maybeCorrupt'))),
                () => StackError.of({ _tag: 'Failed', operation, step: 'run' }, stackName, 'Pulumi reported an invalid resource state'),
            ),
            Effect.onExit(
                Effect.fnUntraced(function* (exit) {
                    const { page, outputs } = exit.pipe(
                        Exit.getSuccess,
                        Option.getOrElse(() => stackPage),
                    );
                    const url = Option.all({ page, console: Option.flatMapNullishOr(account, (held) => (shared ? held.url : undefined)) }).pipe(Option.map(({ page: path, console }) => new URL(`/${qualified}${path}`, console).href));
                    const text = yield* encodeStackResult({ project, stack: qualified, checkout: revision, platform: locked, operation, result: Exit.isSuccess(exit) ? 'succeeded' : 'failed', summary: MutableRef.get(summary), url, outputs });
                    yield* Option.match(record, { onNone: () => Effect.void, onSome: (file) => Effect.andThen(fs.makeDirectory(dirname(file), { recursive: true }), fs.writeFileString(file, `${text}\n`, { flag: 'a' })) });
                }),
            ),
        );
    }),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

stacks.pipe(Command.run({ version: '0.0.0' }), Effect.provide(layer), runMain());
