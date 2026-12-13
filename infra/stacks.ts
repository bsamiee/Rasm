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
import { Array, Config, DateTime, Effect, FileSystem, MutableRef, Option, Path, Record, Schema, Struct } from 'effect';
import { Argument, Command, Flag } from 'effect/cli';
import { InfraError } from '#/errors';
import manifest from '#/package.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const { cloud } = manifest.nx.metadata.pulumi;

const operations = {
    up: (stack: automation.Stack, options: automation.UpOptions) => stack.up({ ...options, refresh: true, runProgram: true, showSecrets: false }),
    preview: (stack: automation.Stack, options: automation.PreviewOptions) => stack.preview({ ...options, refresh: true, runProgram: true, diff: true }),
    destroy: (stack: automation.Stack, options: automation.DestroyOptions) => stack.destroy({ ...options, remove: true, showSecrets: false }),
};

// --- [MODELS] --------------------------------------------------------------------------

const Rows = <const K extends string>(keys: readonly K[]) => Schema.fromJsonString(Schema.StructWithRest(Schema.Struct(Struct.Record(keys, Schema.NonEmptyString)), [Schema.Record(Schema.String, Schema.String)]));
const automationSecrets = ['DOPPLER_IAC_TOKEN', 'PULUMI_ACCESS_TOKEN'] as const;
const Hosted = Rows(automationSecrets);
const Revision = Schema.String.check(Schema.isPattern(/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/u));
const readHead = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['# branch.oid ', Revision]));
const Receipt = Schema.fromJsonString(
    Schema.Struct({
        stack: Schema.NonEmptyString,
        revision: Schema.optionalKey(Revision),
        operation: Schema.Literals(Struct.keys(operations)),
        result: Schema.Literal('succeeded'),
        startTime: Schema.DateTimeUtcFromString,
        endTime: Schema.DateTimeUtcFromString,
        resourceChanges: Schema.Record(Schema.String, Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (config: 'dev' | 'deploy') => Effect.map(run(['doppler', 'secrets', 'download', '--no-file', '--format', 'json', '--config', config]), Struct.get('stdout'));
const readRevision = Effect.flatMap(run(['git', 'rev-parse', 'HEAD'], { cwd: workspaceRoot }), ({ stdout }) => Schema.decodeEffect(Revision)(stdout.trim()));
const cleanRevision = Effect.fnUntraced(function* () {
    const { stdout } = yield* run(['git', '--no-optional-locks', 'status', '--porcelain=v2', '--branch', '--no-ahead-behind', '-z'], { cwd: workspaceRoot });
    const entries = stdout.split('\0');
    if (entries.some((entry) => entry !== '' && !entry.startsWith('# '))) {
        return yield* InfraError.of({ _tag: 'DirtyCheckout' }, workspaceRoot);
    }
    const [, head] = yield* Effect.fromOption(Array.findFirst(entries, readHead), () => InfraError.of({ _tag: 'Missing' }, `${workspaceRoot} HEAD revision`));
    return head;
});
const cloudEnv = (rows: typeof Hosted.Type) => ({ ...rows, PULUMI_BACKEND_URL: cloud.backend, DOPPLER_TOKEN: rows.DOPPLER_IAC_TOKEN });

const cloudRepository = Effect.gen(function* () {
    const { Repository } = yield* Effect.tryPromise({ try: () => import('#/repository'), catch: InfraError.from({ _tag: 'Unloadable' }, 'repository program') });
    const [repository, rows] = yield* Effect.all([Repository.read, Effect.flatMap(read('deploy'), Schema.decodeEffect(Rows([...Repository.secrets, ...automationSecrets])))], { concurrency: 'unbounded' });
    const { program, GOOGLE_PROJECT } = repository.stack(rows);
    return { stackName: cloud.stack, program, env: { ...cloudEnv(rows), GOOGLE_PROJECT } };
});

const localMachine = Effect.gen(function* () {
    const { Machine } = yield* Effect.tryPromise({ try: () => import('#/machine'), catch: InfraError.from({ _tag: 'Unloadable' }, 'machine program') });
    const rows = yield* Effect.flatMap(read('dev'), Schema.decodeEffect(Rows(Machine.secrets.installed)));
    return { stackName: Machine.local.host, program: Machine.install(rows), env: {} };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const stacks = Command.make(
    'stacks',
    {
        action: Argument.Literals('action', ['install', 'deploy']),
        operation: Flag.Literals('operation', [...Struct.keys(operations), 'converge']).pipe(Flag.withDefault('up')),
        stack: Flag.optional(Flag.String('stack')),
        revision: Flag.optional(Flag.String('revision').pipe(Flag.withSchema(Revision))),
        production: Flag.Boolean('production').pipe(Flag.withDefault(false)),
        expectNoChanges: Flag.Boolean('expect-no-changes').pipe(Flag.withDefault(false)),
    },
    Effect.fnUntraced(function* ({ action, operation, stack, revision, production, expectNoChanges }) {
        const [fs, resultFile] = yield* Effect.all([FileSystem.FileSystem, Config.option(Config.NonEmptyString('PULUMI_RESULT_FILE'))]);
        const plan = operation === 'converge' ? (['up', 'preview'] as const) : ([operation] as const);
        const deploy = action === 'deploy';
        const needsRevision = Option.isSome(revision) || (deploy && (plan[0] !== 'preview' || Option.isSome(resultFile)));
        const commit = yield* needsRevision ? Effect.asSome(deploy && plan[0] === 'up' ? cleanRevision() : readRevision) : Effect.succeedNone;
        if (Option.isSome(revision) && revision.value !== Option.getOrUndefined(commit)) {
            return yield* InfraError.of({ _tag: 'WrongRevision', expected: revision.value }, Option.getOrElse(commit, () => workspaceRoot));
        }
        const cwd = process.cwd();
        const infrastructure = cwd === import.meta.dirname;
        const { stackName, program, env } = yield* infrastructure
            ? deploy
                ? cloudRepository
                : localMachine
            : Effect.gen(function* () {
                  const path = yield* Path.Path;
                  const project = yield* Effect.fromOption(path.resolveWithin(workspaceRoot, relative(workspaceRoot, cwd)), () => InfraError.of({ _tag: 'Missing' }, cwd));
                  const [{ hostingStack }, rows] = yield* Effect.all(
                      [
                          Effect.tryPromise({ try: () => import('#/hosting'), catch: InfraError.from({ _tag: 'Unloadable' }, 'hosting program') }),
                          deploy ? Effect.asSome(Effect.flatMap(read('deploy'), Schema.decodeEffect(Hosted))) : Effect.succeedNone,
                      ],
                      { concurrency: 'unbounded' },
                  );
                  const plan = yield* hostingStack(project, Option.map(rows, (held) => ({ production, rows: held })));
                  return { ...plan, env: Option.match(rows, { onNone: () => ({}), onSome: cloudEnv }) };
              });
        if (Option.isSome(stack) && stack.value !== stackName) {
            return yield* InfraError.of({ _tag: 'Missing', available: [stackName] }, stack.value);
        }
        const envVars = deploy
            ? env
            : yield* Effect.gen(function* () {
                  const stateHome = yield* Config.NonEmptyString('XDG_STATE_HOME').pipe(Config.withDefault(join(homedir(), '.local', 'state')));
                  const localBackend = join(stateHome, 'pulumi');
                  yield* fs.makeDirectory(localBackend, { recursive: true });
                  return { PULUMI_BACKEND_URL: pathToFileURL(localBackend).href, PULUMI_CONFIG_PASSPHRASE: '' };
              });
        const services = yield* Effect.context<Effect.Services<typeof program>>();
        const workDir = yield* fs.makeTempDirectoryScoped();
        const target = deploy ? automation.fullyQualifiedStackName(cloud.organization, cloud.project, stackName) : stackName;
        const handlers = { color: 'never', ...Struct.Record(['onOutput', 'onError'], (line: string) => process.stderr.write(line.replaceAll(/^(?=.)/gmu, `${target} | `))) } as const;
        const args = { stackName: target, projectName: cloud.project, program: () => Effect.runPromiseWith(services)<Readonly<Record<string, unknown>>, Effect.Error<typeof program>>(program) };
        const options = { workDir, envVars, projectSettings: { name: cloud.project, runtime: 'nodejs', main: import.meta.dirname } } as const;
        const running = yield* Effect.tryPromise({
            try: () => (plan[0] === 'up' && !(infrastructure && deploy) ? automation.LocalWorkspace.createOrSelectStack(args, options) : automation.LocalWorkspace.selectStack(args, options)),
            catch: InfraError.from({ _tag: 'StackFailed', operation, step: 'open' }, target),
        });
        yield* Effect.forEach(
            plan,
            Effect.fnUntraced(function* (phase) {
                const summary = MutableRef.make<{ readonly event: automation.SummaryEvent; readonly sequence: number; readonly timestamp: number } | undefined>(undefined);
                const observe = Option.map(resultFile, () => ({
                    onEvent: ({ summaryEvent, sequence, timestamp }: automation.EngineEvent) => {
                        if (summaryEvent !== undefined) {
                            MutableRef.update(summary, (previous) => (previous === undefined || previous.sequence <= sequence ? { event: summaryEvent, sequence, timestamp } : previous));
                        }
                    },
                }));
                yield* Effect.tryPromise({
                    try: (signal): Promise<automation.UpResult | automation.PreviewResult | automation.DestroyResult> =>
                        operations[phase](running, { ...handlers, expectNoChanges: expectNoChanges || (operation === 'converge' && phase === 'preview'), ...Record.getSomes({ message: commit }), ...Option.getOrUndefined(observe), signal }),
                    catch: InfraError.from({ _tag: 'StackFailed', operation: phase, step: 'run' }, target),
                });
                if (Option.isSome(resultFile)) {
                    const { event, timestamp } = yield* Effect.fromOption(Option.fromUndefinedOr(MutableRef.get(summary)), () => InfraError.of({ _tag: 'Missing' }, `${target} ${phase} engine summary`));
                    if (event.maybeCorrupt) {
                        return yield* InfraError.of({ _tag: 'StackFailed', operation: phase, step: 'run' }, target, 'Pulumi reported an invalid resource state');
                    }
                    const receipt = yield* Schema.encodeEffect(Receipt)({
                        stack: target,
                        ...Record.getSomes({ revision: commit }),
                        operation: phase,
                        result: 'succeeded',
                        startTime: DateTime.makeUnsafe((timestamp - event.durationSeconds) * 1000),
                        endTime: DateTime.makeUnsafe(timestamp * 1000),
                        resourceChanges: event.resourceChanges,
                    });
                    yield* fs.writeFileString(resultFile.value, `${receipt}\n`, { flag: 'a' });
                }
            }),
            { discard: true },
        );
    }, Effect.scoped),
);

stacks.pipe(Command.run({ version: '0.0.0' }), Effect.provide(layer), runMain());
