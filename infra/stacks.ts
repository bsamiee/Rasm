#!/usr/bin/env node
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { workspaceRoot } from '@nx/devkit';
import { automation } from '@pulumi/pulumi';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Config, Effect, FileSystem, MutableRef, Option, Schema, String, Struct } from 'effect';
import { Argument, Command, Flag } from 'effect/cli';
import { readNxJson } from 'nx/src/config/nx-json';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { InfraError } from '#/errors';
import { Fleet } from '#/fleet';

// --- [CONSTANTS] -----------------------------------------------------------------------

const operations = {
    up: (stack: automation.Stack, options: automation.UpOptions) => stack.up({ ...options, runProgram: true }),
    preview: (stack: automation.Stack, options: automation.PreviewOptions) => stack.preview({ ...options, runProgram: true, diff: true }),
    destroy: (stack: automation.Stack, options: automation.DestroyOptions) => stack.destroy({ ...options, remove: true }),
};

// --- [MODELS] --------------------------------------------------------------------------

const Rows = <const K extends string>(keys: readonly K[]) => Schema.fromJsonString(Schema.StructWithRest(Schema.Struct(Struct.Record(keys, Schema.NonEmptyString)), [Schema.Record(Schema.String, Schema.String)]));
const automationSecrets = ['DOPPLER_IAC_TOKEN', 'PULUMI_ACCESS_TOKEN'] as const;
const Hosted = Rows(automationSecrets);
const readHead = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['# branch.oid ', Schema.String.check(Schema.isPattern(/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/u))]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (config: 'dev' | 'deploy') => Effect.map(run(['doppler', 'secrets', 'download', '--no-file', '--format', 'json', '--config', config]), Struct.get('stdout'));
const readCheckout = Effect.map(run(['git', '--no-optional-locks', 'status', '--porcelain=v2', '--branch', '--no-ahead-behind', '-z'], { cwd: workspaceRoot }), ({ stdout }) => {
    const entries = stdout.split('\0').filter(String.isNonEmpty);
    return {
        head: Option.map(
            Array.findFirst(entries, (entry) => readHead(entry)),
            ([, head]) => head,
        ),
        clean: entries.every(String.startsWith('# ')),
    };
});
const readPublished = Effect.sync(() => getBaseRef(readNxJson(workspaceRoot))).pipe(
    Effect.flatMap((base) => run(['git', 'rev-list', '--max-count=1', 'HEAD', `^${base}`], { cwd: workspaceRoot })),
    Effect.map(({ stdout }) => String.isEmpty(stdout.trim())),
);
const converged = Effect.fnUntraced(function* (stack: automation.Stack) {
    const [{ head, clean }, latest] = yield* Effect.all([readCheckout, Effect.tryPromise({ try: () => stack.info(), catch: InfraError.from({ _tag: 'StackFailed', operation: 'history', step: 'run' }, stack.name) })], { concurrency: 'unbounded' });
    return clean && latest?.kind === 'update' && latest.result === 'succeeded' && latest.environment['git.dirty'] === 'false' && Option.exists(head, (oid) => oid === latest.environment['git.head']);
});
const cloudEnv = (rows: typeof Hosted.Type) => ({ ...rows, DOPPLER_TOKEN: rows.DOPPLER_IAC_TOKEN });
const localBackend = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const stateHome = yield* Config.NonEmptyString('XDG_STATE_HOME').pipe(Config.withDefault(join(homedir(), '.local', 'state')));
    const backend = join(stateHome, 'pulumi');
    yield* fs.makeDirectory(backend, { recursive: true });
    return { PULUMI_BACKEND_URL: pathToFileURL(backend).href, PULUMI_CONFIG_PASSPHRASE: '' };
});

const cloudRepository = Effect.gen(function* () {
    const { Repository } = yield* Effect.tryPromise({ try: () => import('#/repository'), catch: InfraError.from({ _tag: 'Unloadable' }, 'repository program') });
    const [repository, rows] = yield* Effect.all([Repository.read, Effect.flatMap(read('deploy'), Schema.decodeEffect(Rows([...Repository.secrets, ...automationSecrets])))], { concurrency: 'unbounded' });
    const { program, GOOGLE_PROJECT } = repository.stack(rows);
    return { stackName: repository.workspace.name, program, env: { ...cloudEnv(rows), GOOGLE_PROJECT } };
});

const localMachine = Effect.gen(function* () {
    const { Machine } = yield* Effect.tryPromise({ try: () => import('#/machine'), catch: InfraError.from({ _tag: 'Unloadable' }, 'machine program') });
    const [site, rows, env] = yield* Effect.all([Machine.local, Effect.flatMap(read('dev'), Schema.decodeEffect(Rows(Machine.secrets))), localBackend], { concurrency: 'unbounded' });
    return { stackName: site.host, program: Machine.install(site, rows), env };
});

const infrastructureStacks = { install: localMachine, deploy: cloudRepository };

// --- [COMPOSITION] ---------------------------------------------------------------------

const stacks = Command.make(
    'stacks',
    {
        action: Argument.Literals('action', ['install', 'deploy']),
        operation: Flag.Literals('operation', Struct.keys(operations)).pipe(Flag.withDefault('up')),
        config: Flag.Path('config', { pathType: 'file', mustExist: true }).pipe(Flag.optional),
    },
    Effect.fnUntraced(function* ({ action, operation, config }) {
        const deploy = action === 'deploy';
        yield* deploy && operation === 'up' ? readCheckout.pipe(Effect.filterOrFail(Struct.get('clean'), () => InfraError.of({ _tag: 'DirtyCheckout' }, workspaceRoot))) : Effect.void;
        const infrastructure = Option.isNone(config);
        const { stackName, program, env } = yield* Option.match(config, {
            onNone: () => infrastructureStacks[action],
            onSome: Effect.fnUntraced(function* (file) {
                const [{ Hosting }, published, rows, { cloudflare }] = yield* Effect.all(
                    [
                        Effect.tryPromise({ try: () => import('#/hosting'), catch: InfraError.from({ _tag: 'Unloadable' }, 'hosting program') }),
                        deploy ? Effect.asSome(readPublished) : Effect.succeedNone,
                        deploy ? Effect.flatMap(read('deploy'), Schema.decodeEffect(Hosted)).pipe(Effect.map(cloudEnv)) : Effect.flatMap(read('dev'), Schema.decodeEffect(Rows([]))),
                        Fleet.read,
                    ],
                    { concurrency: 'unbounded' },
                );
                const hosting = yield* Hosting.load(resolve(file));
                return { ...(yield* hosting.plan(published, { ...rows, CLOUDFLARE_ACCOUNT_ID: cloudflare.accountId })), env: deploy ? rows : yield* localBackend };
            }),
        });
        const services = yield* Effect.context<Effect.Services<typeof program>>();
        const unopened = InfraError.from({ _tag: 'StackFailed', operation, step: 'open' }, stackName);
        const workspace = yield* Effect.tryPromise({
            try: () => automation.LocalWorkspace.create({ workDir: import.meta.dirname, envVars: env, program: () => Effect.runPromiseWith(services)<Readonly<Record<string, unknown>>, Effect.Error<typeof program>>(program) }),
            catch: unopened,
        });
        const stack = yield* Effect.tryPromise({ try: () => (operation === 'up' && !(infrastructure && deploy) ? automation.Stack.createOrSelect : automation.Stack.select)(stackName, workspace), catch: unopened });
        const expectNoChanges = operation === 'preview' ? yield* converged(stack) : false;
        const corrupt = MutableRef.make(false);
        yield* Effect.tryPromise({
            try: (signal) =>
                operations[operation](stack, {
                    color: 'never',
                    ...Struct.Record(['onOutput', 'onError'], (line: string) => process.stderr.write(line.replaceAll(/^(?=.)/gmu, `${stackName} | `))),
                    onEvent: ({ summaryEvent }) => {
                        MutableRef.update(corrupt, (held) => held || summaryEvent?.maybeCorrupt === true);
                    },
                    expectNoChanges,
                    signal,
                }).then(() => MutableRef.get(corrupt)),
            catch: InfraError.from({ _tag: 'StackFailed', operation, step: 'run' }, stackName),
        }).pipe(Effect.filterOrFail(Boolean.not, () => InfraError.of({ _tag: 'StackFailed', operation, step: 'run' }, stackName, 'Pulumi reported an invalid resource state')));
    }),
);

stacks.pipe(Command.run({ version: '0.0.0' }), Effect.provide(layer), runMain());
