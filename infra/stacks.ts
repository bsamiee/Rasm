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
import { Array, Config, Effect, Exit, FileSystem, flow, Option, type Path, Record, Schema, Struct } from 'effect';
import { Argument, Command, Flag } from 'effect/cli';
import type { ChildProcessSpawner } from 'effect/process';
import { InfraError } from '#/errors';
import { hostingStacks } from '#/hosting';
import { Machine } from '#/machine';
import manifest from '#/package.json' with { type: 'json' };
import { Repository } from '#/repository';

// --- [MODELS] --------------------------------------------------------------------------

const Rows = <const K extends string>(keys: readonly K[]) => Schema.fromJsonString(Schema.StructWithRest(Schema.Struct(Struct.Record(keys, Schema.NonEmptyString)), [Schema.Record(Schema.String, Schema.String)]));
const Installed = Rows(Machine.secrets.installed);
const Deployed = Rows([...Machine.secrets.installed, ...Machine.secrets.provisioned, ...Repository.secrets, 'DOPPLER_IAC_TOKEN']);

// --- [TABLES] --------------------------------------------------------------------------

const operations = {
    up: { reversed: false, open: automation.Stack.createOrSelect, run: (stack: automation.Stack, options: automation.UpOptions) => stack.up({ ...options, refresh: true, runProgram: true }) },
    preview: { reversed: false, open: automation.Stack.select, run: (stack: automation.Stack, options: automation.PreviewOptions) => stack.preview({ ...options, refresh: true, runProgram: true, diff: true }) },
    destroy: { reversed: true, open: automation.Stack.select, run: (stack: automation.Stack, options: automation.DestroyOptions) => stack.destroy({ ...options, remove: true }) },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (config: (typeof Repository.configs)[number]) => Effect.map(run(['doppler', 'secrets', 'download', '--no-file', '--format', 'json', '--config', config]), Struct.get('stdout'));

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
        const [fs, stateHome, services] = yield* Effect.all([FileSystem.FileSystem, Config.NonEmptyString('XDG_STATE_HOME').pipe(Config.withDefault(join(homedir(), '.local', 'state'))), Effect.context<FileSystem.FileSystem | Path.Path | ChildProcessSpawner.ChildProcessSpawner>()]);
        const localBackend = join(stateHome, 'pulumi');
        const deploy = action === 'deploy' ? Option.some({ production, rows: yield* Effect.flatMap(read('deploy'), Schema.decodeEffect(Deployed)) }) : Option.none();
        const root = relative(workspaceRoot, process.cwd()) || '.';
        const programs = Option.match(deploy, {
            onNone: () => Effect.flatMap(read('dev'), Schema.decodeEffect(Installed)).pipe(Effect.map((rows) => [[{ stackName: Machine.local.host, program: Machine.install(rows) }]])),
            onSome: ({ rows }) => Effect.map(Repository.read, (repository) => [[{ stackName: repository.project, program: repository.stack(rows) }], Record.collect(Machine.hosts, (host) => ({ stackName: host, program: Machine.provision(host, repository, rows) }))]),
        });
        const hosted = Effect.try({ try: () => Record.findFirst(readCachedProjectGraph().nodes, ({ data }) => data.root === root), catch: InfraError.from({ _tag: 'Unloadable' }, `${root} project graph`) }).pipe(
            Effect.flatMap((found) => Effect.fromOption(found, () => InfraError.of({ _tag: 'Missing' }, root))),
            Effect.flatMap(([, node]) => hostingStacks(node, deploy)),
            Effect.map(Array.of),
        );
        const groups = yield* process.cwd() === import.meta.dirname ? programs : hosted;
        const selected = groups.map((group) => group.filter(({ stackName }) => Option.match(stack, { onNone: () => true, onSome: (name) => name === stackName })));
        yield* Effect.when(
            InfraError.of(
                { _tag: 'Missing', available: groups.flat().map(Struct.get('stackName')) },
                Option.getOrElse(stack, () => process.cwd()),
            ),
            Effect.succeed(selected.flat().length === 0),
        );
        yield* Effect.when(fs.makeDirectory(localBackend, { recursive: true }), Effect.succeed(Option.isNone(deploy)));
        yield* Effect.forEach(
            operations[operation].reversed ? selected.toReversed() : selected,
            flow(
                Effect.forEach(
                    Effect.fnUntraced(
                        function* ({ stackName, program }: (typeof groups)[number][number]) {
                            const workDir = yield* fs.makeTempDirectoryScoped();
                            const handlers = { color: 'never', ...Struct.Record(['onOutput', 'onError'], (text: string) => process.stderr.write(text.replaceAll(/^(?=.)/gmu, `${stackName} | `))) } as const;
                            const settings = {
                                program: () => Effect.runPromiseWith(services)<Readonly<Record<string, unknown>>, Effect.Error<typeof program>>(program),
                                workDir,
                                envVars: Option.match(deploy, { onNone: () => ({ PULUMI_BACKEND_URL: pathToFileURL(localBackend).href, PULUMI_CONFIG_PASSPHRASE: '' }), onSome: ({ rows }) => ({ ...rows, DOPPLER_TOKEN: rows.DOPPLER_IAC_TOKEN }) }),
                                projectSettings: { name: manifest.name.replace('@', '').replace('/', '-'), runtime: 'nodejs', main: import.meta.dirname },
                            } satisfies automation.LocalWorkspaceOptions;
                            const workspace = yield* Effect.tryPromise({ try: () => automation.LocalWorkspace.create(settings), catch: InfraError.from({ _tag: 'StackFailed', operation, step: 'workspace' }, stackName) });
                            const running = yield* Effect.tryPromise({ try: () => operations[operation].open(stackName, workspace), catch: InfraError.from({ _tag: 'StackFailed', operation, step: 'open' }, stackName) });
                            yield* Effect.tryPromise({ try: (signal): Promise<unknown> => operations[operation].run(running, { ...handlers, expectNoChanges, signal }), catch: InfraError.from({ _tag: 'StackFailed', operation, step: 'run' }, stackName) });
                        },
                        Effect.scoped,
                        Effect.exit,
                    ),
                    { concurrency: 'unbounded' },
                ),
                Effect.flatMap(Exit.asVoidAll),
            ),
            { discard: true },
        );
    }),
);

stacks.pipe(Command.run({ version: '0.0.0' }), Effect.provide(layer), runMain());
