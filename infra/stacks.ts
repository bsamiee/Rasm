#!/usr/bin/env node
import { homedir } from 'node:os';
import { join, relative } from 'node:path';
import process from 'node:process';
import { pathToFileURL } from 'node:url';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { readCachedProjectGraph, workspaceRoot } from '@nx/devkit';
import { automation } from '@pulumi/pulumi';
import { run } from '@rasm/process/child/run';
import { Config, DateTime, Effect, FileSystem, MutableRef, Option, Record, Schema, Struct } from 'effect';
import { Argument, Command, Flag } from 'effect/cli';
import { InfraError } from '#/errors';
import { hostingStack } from '#/hosting';
import { Machine } from '#/machine';
import manifest from '#/package.json' with { type: 'json' };
import { Repository } from '#/repository';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { cloud } = manifest.nx.metadata.pulumi;

const operations = {
    up: (stack: automation.Stack, options: automation.UpOptions) => stack.up({ ...options, refresh: true, runProgram: true, showSecrets: false }),
    preview: (stack: automation.Stack, options: automation.PreviewOptions) => stack.preview({ ...options, refresh: true, runProgram: true, diff: true }),
    destroy: (stack: automation.Stack, options: automation.DestroyOptions) => stack.destroy({ ...options, remove: true, showSecrets: false }),
};

// --- [MODELS] --------------------------------------------------------------------------

const Rows = <const K extends string>(keys: readonly K[]) => Schema.fromJsonString(Schema.StructWithRest(Schema.Struct(Struct.Record(keys, Schema.NonEmptyString)), [Schema.Record(Schema.String, Schema.String)]));
const Installed = Rows(Machine.secrets.installed);
const Deployed = Rows([...Repository.secrets, 'DOPPLER_IAC_TOKEN', 'PULUMI_ACCESS_TOKEN']);
const Revision = Schema.String.check(Schema.isPattern(/^(?:[a-f0-9]{40}|[a-f0-9]{64})$/u));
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

const read = (config: (typeof Repository.configs)[number]) => Effect.map(run(['doppler', 'secrets', 'download', '--no-file', '--format', 'json', '--config', config]), Struct.get('stdout'));
const revision = Effect.flatMap(run(['git', 'rev-parse', 'HEAD'], { cwd: workspaceRoot }), ({ stdout }) => Schema.decodeEffect(Revision)(stdout.trim()));

// --- [COMPOSITION] ---------------------------------------------------------------------

const stacks = Command.make(
    'stacks',
    {
        action: Argument.Literals('action', ['install', 'deploy']),
        operation: Flag.Literals('operation', Struct.keys(operations)).pipe(Flag.withDefault('up')),
        stack: Flag.optional(Flag.String('stack')),
        production: Flag.Boolean('production').pipe(Flag.withDefault(false)),
        expectNoChanges: Flag.Boolean('expect-no-changes').pipe(Flag.withDefault(false)),
    },
    Effect.fnUntraced(function* ({ action, operation, stack, production, expectNoChanges }) {
        const [fs, resultFile] = yield* Effect.all([FileSystem.FileSystem, Config.option(Config.NonEmptyString('PULUMI_RESULT_FILE'))]);
        if (action === 'deploy' && operation === 'up') {
            yield* run(['git', 'status', '--porcelain'], { cwd: workspaceRoot }).pipe(
                Effect.filterOrFail(
                    ({ stdout }) => stdout === '',
                    () => InfraError.of({ _tag: 'DirtyCheckout' }, workspaceRoot),
                ),
            );
        }
        const deploy = action === 'deploy' ? Option.some({ production, rows: yield* Effect.flatMap(read('deploy'), Schema.decodeEffect(Deployed)) }) : Option.none();
        const root = relative(workspaceRoot, process.cwd()) || '.';
        const infrastructure = process.cwd() === import.meta.dirname;
        const { stackName, program, ...providerEnv } = yield* infrastructure
            ? Option.match(deploy, {
                  onNone: () => Effect.flatMap(read('dev'), Schema.decodeEffect(Installed)).pipe(Effect.map((rows) => ({ stackName: Machine.local.host, program: Machine.install(rows) }))),
                  onSome: ({ rows }) => Effect.map(Repository.read, (repository) => ({ stackName: cloud.stack, ...repository.stack(rows) })),
              })
            : Effect.try({ try: () => Record.findFirst(readCachedProjectGraph().nodes, ({ data }) => data.root === root), catch: InfraError.from({ _tag: 'Unloadable' }, `${root} project graph`) }).pipe(
                  Effect.flatMap((found) => Effect.fromOption(found, () => InfraError.of({ _tag: 'Missing' }, root))),
                  Effect.flatMap(([, node]) => hostingStack(node, deploy)),
              );
        if (Option.isSome(stack) && stack.value !== stackName) {
            return yield* InfraError.of({ _tag: 'Missing', available: [stackName] }, stack.value);
        }
        const envVars = yield* Option.match(deploy, {
            onNone: Effect.fnUntraced(function* () {
                const stateHome = yield* Config.NonEmptyString('XDG_STATE_HOME').pipe(Config.withDefault(join(homedir(), '.local', 'state')));
                const localBackend = join(stateHome, 'pulumi');
                yield* fs.makeDirectory(localBackend, { recursive: true });
                return { PULUMI_BACKEND_URL: pathToFileURL(localBackend).href, PULUMI_CONFIG_PASSPHRASE: '' };
            }),
            onSome: ({ rows }) => Effect.succeed({ ...rows, PULUMI_BACKEND_URL: cloud.backend, DOPPLER_TOKEN: rows.DOPPLER_IAC_TOKEN }),
        });
        const commit = yield* Option.isSome(deploy) ? Effect.asSome(revision) : Effect.succeedNone;
        const services = yield* Effect.context<Effect.Services<typeof program>>();
        const workDir = yield* fs.makeTempDirectoryScoped();
        const target = Option.isSome(deploy) ? `${cloud.organization}/${cloud.project}/${stackName}` : stackName;
        const handlers = { color: 'never', ...Struct.Record(['onOutput', 'onError'], (line: string) => process.stderr.write(line.replaceAll(/^(?=.)/gmu, `${target} | `))) } as const;
        const workspace = yield* Effect.tryPromise({
            try: () =>
                automation.LocalWorkspace.create({
                    program: () => Effect.runPromiseWith(services)<Readonly<Record<string, unknown>>, Effect.Error<typeof program>>(program),
                    workDir,
                    envVars: { ...envVars, ...providerEnv },
                    projectSettings: { name: cloud.project, runtime: 'nodejs', main: import.meta.dirname },
                }),
            catch: InfraError.from({ _tag: 'StackFailed', operation, step: 'workspace' }, target),
        });
        const open = operation === 'up' && !(infrastructure && Option.isSome(deploy)) ? automation.Stack.createOrSelect : automation.Stack.select;
        const running = yield* Effect.tryPromise({ try: () => open(target, workspace), catch: InfraError.from({ _tag: 'StackFailed', operation, step: 'open' }, target) });
        const summary = MutableRef.make(Option.none<{ readonly event: automation.SummaryEvent; readonly sequence: number; readonly timestamp: number }>());
        const observe = Option.map(resultFile, () => ({
            onEvent: ({ summaryEvent, sequence, timestamp }: automation.EngineEvent) => {
                if (summaryEvent !== undefined) {
                    MutableRef.update(summary, (previous) =>
                        previous.pipe(
                            Option.filter((seen) => seen.sequence > sequence),
                            Option.orElse(() => Option.some({ event: summaryEvent, sequence, timestamp })),
                        ),
                    );
                }
            },
        }));
        yield* Effect.tryPromise({
            try: (signal): Promise<automation.UpResult | automation.PreviewResult | automation.DestroyResult> => operations[operation](running, { ...handlers, expectNoChanges, ...Record.getSomes({ message: commit }), ...Option.getOrUndefined(observe), signal }),
            catch: InfraError.from({ _tag: 'StackFailed', operation, step: 'run' }, target),
        });
        if (Option.isSome(resultFile)) {
            const { event, timestamp } = yield* Effect.fromOption(MutableRef.get(summary), () => InfraError.of({ _tag: 'Missing' }, `${target} ${operation} engine summary`));
            if (event.maybeCorrupt) {
                return yield* InfraError.of({ _tag: 'StackFailed', operation, step: 'run' }, target, 'Pulumi reported an invalid resource state');
            }
            const receipt = yield* Schema.encodeEffect(Receipt)({
                stack: target,
                ...Record.getSomes({ revision: commit }),
                operation,
                result: 'succeeded',
                startTime: DateTime.makeUnsafe((timestamp - event.durationSeconds) * 1000),
                endTime: DateTime.makeUnsafe(timestamp * 1000),
                resourceChanges: event.resourceChanges,
            });
            yield* fs.writeFileString(resultFile.value, `${receipt}\n`, { flag: 'a' });
        }
    }, Effect.scoped),
);

stacks.pipe(Command.run({ version: '0.0.0' }), Effect.provide(layer), runMain());
