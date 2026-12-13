#!/usr/bin/env node
import { homedir } from 'node:os';
import { join, relative } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { workspaceRoot } from '@nx/devkit';
import { automation } from '@pulumi/pulumi';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, FileSystem, MutableRef, Option, Path, Schema, String, Struct } from 'effect';
import { Argument, Command, Flag } from 'effect/cli';
import { InfraError } from '#/errors';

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
const converged = Effect.fnUntraced(function* (stack: automation.Stack) {
    const [{ head, clean }, updates] = yield* Effect.all([readCheckout, Effect.tryPromise({ try: () => stack.history(1, 1), catch: InfraError.from({ _tag: 'StackFailed', operation: 'history', step: 'run' }, stack.name) })], { concurrency: 'unbounded' });
    return clean && Option.exists(Array.head(updates), ({ result, environment }) => result === 'succeeded' && environment['git.dirty'] === 'false' && Option.exists(head, (oid) => oid === environment['git.head']));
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
    return { stackName: repository.project, program, env: { ...cloudEnv(rows), GOOGLE_PROJECT } };
});

const localMachine = Effect.gen(function* () {
    const { Machine } = yield* Effect.tryPromise({ try: () => import('#/machine'), catch: InfraError.from({ _tag: 'Unloadable' }, 'machine program') });
    const rows = yield* Effect.flatMap(read('dev'), Schema.decodeEffect(Rows(Machine.secrets.installed)));
    return { stackName: Machine.local.host, program: Machine.install(rows), env: {} };
});

const infrastructureStacks = { install: localMachine, deploy: cloudRepository };

// --- [COMPOSITION] ---------------------------------------------------------------------

const stacks = Command.make(
    'stacks',
    {
        action: Argument.Literals('action', ['install', 'deploy']),
        operation: Flag.Literals('operation', Struct.keys(operations)).pipe(Flag.withDefault('up')),
        production: Flag.Boolean('production').pipe(Flag.withDefault(false)),
    },
    Effect.fnUntraced(function* ({ action, operation, production }) {
        const deploy = action === 'deploy';
        if (deploy && operation === 'up') {
            yield* readCheckout.pipe(Effect.filterOrFail(Struct.get('clean'), () => InfraError.of({ _tag: 'DirtyCheckout' }, workspaceRoot)));
        }
        const cwd = process.cwd();
        const infrastructure = cwd === import.meta.dirname;
        const { stackName, program, env } = yield* infrastructure
            ? infrastructureStacks[action]
            : Effect.gen(function* () {
                  const path = yield* Path.Path;
                  const project = yield* Effect.fromOption(path.resolveWithin(workspaceRoot, relative(workspaceRoot, cwd)), () => InfraError.of({ _tag: 'Missing' }, cwd));
                  const [{ hostingStack }, rows] = yield* Effect.all([Effect.tryPromise({ try: () => import('#/hosting'), catch: InfraError.from({ _tag: 'Unloadable' }, 'hosting program') }), deploy ? read('deploy').pipe(Effect.flatMap(Schema.decodeEffect(Hosted)), Effect.asSome) : Effect.succeedNone], {
                      concurrency: 'unbounded',
                  });
                  const plan = yield* hostingStack(
                      project,
                      Option.map(rows, (held) => ({ production, rows: held })),
                  );
                  return { ...plan, env: Option.match(rows, { onNone: () => ({}), onSome: cloudEnv }) };
              });
        const envVars = deploy ? env : yield* localBackend;
        const services = yield* Effect.context<Effect.Services<typeof program>>();
        const unopened = InfraError.from({ _tag: 'StackFailed', operation, step: 'open' }, stackName);
        const workspace = yield* Effect.tryPromise({
            try: () => automation.LocalWorkspace.create({ workDir: import.meta.dirname, envVars, program: () => Effect.runPromiseWith(services)<Readonly<Record<string, unknown>>, Effect.Error<typeof program>>(program) }),
            catch: unopened,
        });
        const stack = yield* Effect.tryPromise({ try: () => (operation === 'up' && !(infrastructure && deploy) ? automation.Stack.createOrSelect : automation.Stack.select)(stackName, workspace), catch: unopened });
        const expectNoChanges = operation === 'preview' ? yield* converged(stack) : false;
        const corrupt = MutableRef.make(false);
        yield* Effect.tryPromise({
            try: (signal): Promise<automation.UpResult | automation.PreviewResult | automation.DestroyResult> =>
                operations[operation](stack, {
                    color: 'never',
                    ...Struct.Record(['onOutput', 'onError'], (line: string) => process.stderr.write(line.replaceAll(/^(?=.)/gmu, `${stackName} | `))),
                    onEvent: ({ summaryEvent }) => {
                        MutableRef.update(corrupt, (held) => held || summaryEvent?.maybeCorrupt === true);
                    },
                    expectNoChanges,
                    signal,
                }),
            catch: InfraError.from({ _tag: 'StackFailed', operation, step: 'run' }, stackName),
        });
        if (MutableRef.get(corrupt)) {
            return yield* InfraError.of({ _tag: 'StackFailed', operation, step: 'run' }, stackName, 'Pulumi reported an invalid resource state');
        }
    }),
);

stacks.pipe(Command.run({ version: '0.0.0' }), Effect.provide(layer), runMain());
