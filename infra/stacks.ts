#!/usr/bin/env node
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { workspaceRoot } from '@nx/devkit';
import { automation } from '@pulumi/pulumi';
import { ReasonError } from '@rasm/errors/reason';
import { run } from '@rasm/process/child/run';
import { Array, Config, ConfigProvider, Effect, Exit, FileSystem, MutableRef, Option, Record, Schema, String, Struct } from 'effect';
import { Argument, Command, Flag } from 'effect/cli';
import { readNxJson } from 'nx/src/config/nx-json';
import { getBaseRef } from 'nx/src/utils/command-line-utils';

// --- [CONSTANTS] -----------------------------------------------------------------------

const withoutUpdate = { update: Option.none<number>(), outputs: Record.empty<string, automation.OutputValue>() };
const operations = {
    up: (stack: automation.Stack, options: automation.UpOptions) => stack.up({ ...options, runProgram: true }).then(({ summary, outputs }) => ({ update: Option.some(summary.version), outputs: Record.filter(outputs, ({ secret }) => !secret) })),
    preview: (stack: automation.Stack, options: automation.PreviewOptions) => stack.preview({ ...options, runProgram: true, diff: true }).then(() => withoutUpdate),
    destroy: (stack: automation.Stack, options: automation.DestroyOptions) => stack.destroy({ ...options, remove: true }).then(() => withoutUpdate),
};

// --- [MODELS] --------------------------------------------------------------------------

const PackageManifest = Schema.fromJsonString(
    Schema.Struct({
        name: Schema.NonEmptyString,
        description: Schema.NonEmptyString,
        repository: Schema.Struct({ url: Schema.TemplateLiteralParser(['git+https://github.com/', Schema.NonEmptyString, '/', Schema.NonEmptyString, '.git']) }),
    }),
);
const decodePackageManifest = Schema.decodeEffect(PackageManifest);
const decodeSecrets = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.String)));
const decodeDeployTokens = Schema.decodeUnknownEffect(Schema.Struct(Struct.Record(['DOPPLER_IAC_TOKEN', 'PULUMI_ACCESS_TOKEN'], Schema.NonEmptyString)));
const decodeHead = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['# branch.oid ', Schema.String.check(Schema.isPattern(/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/u))]));
const encodeStackResult = Schema.encodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            project: Schema.NonEmptyString,
            stack: Schema.NonEmptyString,
            operation: Schema.Literals(Struct.keys(operations)),
            result: Schema.Literals(['succeeded', 'failed']),
            summary: Schema.OptionFromOptionalKey(Schema.Unknown),
            url: Schema.OptionFromOptionalKey(Schema.String),
            outputs: Schema.Record(Schema.String, Schema.Unknown),
        }),
    ),
);

// --- [ERRORS] --------------------------------------------------------------------------

class StackError extends ReasonError.tagged<StackError>()('StackError', {
    DirtyCheckout: {},
    Failed: { operation: Schema.String, step: Schema.Literals(['open', 'run']) },
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPackageManifest = FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, 'package.json'))).pipe(Effect.flatMap(decodePackageManifest));
const readCheckout = Effect.map(run(['git', '--no-optional-locks', 'status', '--porcelain=v2', '--branch', '--no-ahead-behind', '-z'], { cwd: workspaceRoot }), ({ stdout }) => {
    const entries = stdout.split('\0').filter(String.isNonEmpty);
    return {
        head: Option.map(
            Array.findFirst(entries, (entry) => decodeHead(entry)),
            ([, head]) => head,
        ),
        clean: entries.every(String.startsWith('# ')),
    };
});
const isHeadMerged = Effect.sync(() => getBaseRef(readNxJson(workspaceRoot))).pipe(
    Effect.flatMap((base) => run(['git', 'rev-list', '--max-count=1', 'HEAD', `^${base}`], { cwd: workspaceRoot })),
    Effect.map(({ stdout }) => String.isEmpty(stdout.trim())),
);
const isHeadDeployed = Effect.fnUntraced(function* (stack: automation.Stack) {
    const [{ head, clean }, latest] = yield* Effect.all([readCheckout, Effect.tryPromise({ try: () => stack.info(), catch: StackError.from({ _tag: 'Failed', operation: 'history', step: 'run' }, stack.name) })], { concurrency: 'unbounded' });
    return clean && latest?.kind === 'update' && latest.result === 'succeeded' && latest.environment['git.dirty'] === 'false' && Option.exists(head, (oid) => oid === latest.environment['git.head']);
});
const localBackend = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const stateHome = yield* Config.NonEmptyString('XDG_STATE_HOME').pipe(Config.withDefault(join(homedir(), '.local', 'state')));
    const backend = join(stateHome, 'pulumi');
    yield* fs.makeDirectory(backend, { recursive: true });
    return { PULUMI_BACKEND_URL: pathToFileURL(backend).href, PULUMI_CONFIG_PASSPHRASE: '' };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const stacks = Command.make(
    'stacks',
    {
        action: Argument.Literals('action', ['install', 'deploy']),
        operation: Flag.Literals('operation', Struct.keys(operations)).pipe(Flag.withDefault('up')),
        appConfig: Flag.Path('app-config', { pathType: 'file', mustExist: true }).pipe(Flag.optional),
    },
    Effect.fnUntraced(function* ({ action, operation, appConfig }) {
        const isDeploy = action === 'deploy';
        yield* isDeploy && operation === 'up' ? readCheckout.pipe(Effect.filterOrFail(Struct.get('clean'), () => StackError.of({ _tag: 'DirtyCheckout' }, workspaceRoot))) : Effect.void;
        const [{ name, description, repository }, secrets, project, artifacts] = yield* Effect.all(
            [readPackageManifest, Effect.flatMap(run(['doppler', 'secrets', 'download', '--no-file', '--format', 'json', '--config', isDeploy ? 'deploy' : 'dev']), ({ stdout }) => decodeSecrets(stdout)), Config.NonEmptyString('NX_TASK_TARGET_PROJECT'), Config.NonEmptyString('ARTIFACTS_DIR')],
            { concurrency: 'unbounded' },
        );
        const localDomain = `${name}.localhost`;
        const googleProject = `${name}-release`;
        const { stackName, program } = yield* Option.match(appConfig, {
            onNone: () =>
                isDeploy
                    ? Effect.map(
                          Effect.promise(() => import('#/cloud')),
                          ({ createCloudResources }) => ({ stackName: name, program: createCloudResources({ description, owner: repository.url[1], name: repository.url[3], googleProject }) }),
                      )
                    : Effect.map(
                          Effect.promise(() => import('#/docker-host')),
                          ({ DockerHost }) => DockerHost.stack(localDomain),
                      ),
            onSome: Effect.fnUntraced(function* (file) {
                const { Hosting } = yield* Effect.promise(() => import('#/hosting'));
                const hosting = yield* Hosting.load(resolve(file));
                return yield* isDeploy ? Effect.map(isHeadMerged, (isMerged) => hosting.cloudflareStack(isMerged ? 'production' : 'preview')) : hosting.containerStack(localDomain);
            }),
        });
        const envVars = yield* isDeploy ? Effect.map(decodeDeployTokens(secrets), ({ DOPPLER_IAC_TOKEN }) => ({ ...secrets, DOPPLER_TOKEN: DOPPLER_IAC_TOKEN, GOOGLE_PROJECT: googleProject })) : localBackend;
        const services = yield* Effect.context<Effect.Services<typeof program>>().pipe(Effect.provide(ConfigProvider.layerAdd(ConfigProvider.fromUnknown(secrets), { asPrimary: true })));
        const openFailed = StackError.from({ _tag: 'Failed', operation, step: 'open' }, stackName);
        const workspace = yield* Effect.tryPromise({
            try: () => automation.LocalWorkspace.create({ workDir: import.meta.dirname, envVars, program: () => Effect.runPromiseWith(services)<Record.ReadonlyRecord<string, unknown>, Effect.Error<typeof program>>(program) }),
            catch: openFailed,
        });
        const stack = yield* Effect.tryPromise({ try: () => (operation === 'up' && (!isDeploy || Option.isSome(appConfig)) ? automation.Stack.createOrSelect : automation.Stack.select)(stackName, workspace), catch: openFailed });
        const expectNoChanges = operation === 'preview' ? yield* isHeadDeployed(stack) : false;
        const summary = MutableRef.make(Option.none<automation.SummaryEvent>());
        const fs = yield* FileSystem.FileSystem;
        yield* Effect.tryPromise({
            try: (signal: AbortSignal) =>
                operations[operation](stack, {
                    onOutput: (out: string) => {
                        process.stdout.write(out);
                    },
                    onError: (err: string) => {
                        process.stderr.write(err);
                    },
                    onEvent: ({ summaryEvent }) => {
                        MutableRef.update(summary, (seen) => Option.orElse(Option.fromUndefinedOr(summaryEvent), () => seen));
                    },
                    expectNoChanges,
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
                    const { update, outputs } = exit.pipe(
                        Exit.getSuccess,
                        Option.getOrElse(() => withoutUpdate),
                    );
                    const listed = yield* Effect.option(Effect.tryPromise({ try: () => workspace.listStacks(), catch: StackError.from({ _tag: 'Failed', operation: 'list', step: 'run' }, stackName) }));
                    const url = listed.pipe(
                        Option.flatMap((summaries) => Array.findFirst(summaries, (entry) => entry.name === stackName)),
                        Option.flatMapNullishOr(Struct.get('url')),
                        Option.map((page) => Option.match(update, { onNone: () => page, onSome: (version) => `${page}/updates/${version}` })),
                    );
                    const text = yield* encodeStackResult({ project, stack: stackName, operation, result: Exit.isSuccess(exit) ? 'succeeded' : 'failed', summary: MutableRef.get(summary), url, outputs });
                    yield* fs.makeDirectory(join(artifacts, 'pulumi'), { recursive: true });
                    yield* fs.writeFileString(join(artifacts, 'pulumi', `${stackName}.json`), text);
                }),
            ),
        );
    }),
);

stacks.pipe(Command.run({ version: '0.0.0' }), Effect.provide(layer), runMain());
