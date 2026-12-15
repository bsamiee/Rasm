import { dirname, join } from 'node:path';
import { CommandSession } from '@rasm/bench/command';
import { BenchmarkError } from '@rasm/benchmark/errors';
import type { Suite } from '@rasm/benchmark/suite';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Schema, String } from 'effect';
import { CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

type Context = Parameters<typeof CommandSession.open>[0] & { readonly workspace: string };

// --- [CONSTANTS] -----------------------------------------------------------------------

const INPUTS = join(import.meta.dirname, 'inputs');
const FOUNDRY = { python: '.venv/bin/python', distribution: 'rasm-foundry' } as const;
const DERANG = { crate: 'derang', profile: 'dist' } as const;
const RUNS = 30;

// --- [MODELS] --------------------------------------------------------------------------

const CargoMetadata = Schema.fromJsonString(Schema.Struct({ target_directory: Schema.NonEmptyString, packages: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString })) }));
const Installed = Schema.fromJsonString(Schema.Struct({ script: Schema.NonEmptyString, version: Schema.NonEmptyString, commands: Schema.NonEmptyArray(Schema.NonEmptyString) }));
const Invocation = Schema.fromJsonString(Schema.Struct({ conversationId: Schema.NonEmptyString, modelName: Schema.NonEmptyString }));
const GuardState = Schema.fromJsonString(Schema.Struct({ initial: Schema.String }));
const Messages = Schema.Struct({ id: Schema.optionalKey(Schema.Int), result: Schema.optionalKey(Schema.Unknown) }).pipe(Schema.fromJsonString, Schema.Array);
const Initialized = Schema.Struct({ serverInfo: Schema.Struct({ name: Schema.String, version: Schema.String }) });
const Listed = Schema.Struct({ tools: Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString, inputSchema: Schema.Struct({ type: Schema.Literal('object') }) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const answered = <S extends Schema.Top & { readonly DecodingServices: never }>(output: string, { id, schema, name }: { readonly id: number; readonly schema: S; readonly name: string }) =>
    BenchmarkError.decode(
        Messages,
        name,
    )(output.split('\n').filter(String.isNonEmpty)).pipe(
        Effect.flatMap((messages) => Array.findFirst(messages, (message) => message.id === id).pipe(Effect.fromOption(() => BenchmarkError.of({ _tag: 'Missing', expected: `JSON-RPC response ${id}` }, name)))),
        Effect.flatMap(({ result }) => BenchmarkError.decode(schema, name)(result)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const suites = {
    startup: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const session = yield* CommandSession.open(context);
        const guard = join(context.workspace, 'plugins/antigravity/orchestrate/hooks/orchestrate_guard.py');
        const interpreter = yield* run(['uv', 'python', 'find', '--script', guard], { cwd: context.workspace }).pipe(Effect.map(({ stdout }) => stdout.trim()));
        const python = join(context.workspace, FOUNDRY.python);
        const { script, version, commands } = yield* run(
            [
                python,
                '-I',
                '-c',
                `import json; from importlib.metadata import distribution; held = distribution("${FOUNDRY.distribution}"); (script,) = held.entry_points.select(group="console_scripts"); print(json.dumps({"script": script.name, "version": held.version, "commands": [name for name in script.load() if not name.startswith("-")]}))`,
            ],
            { cwd: context.workspace },
        ).pipe(Effect.flatMap(({ stdout }) => Schema.decodeEffect(Installed)(stdout)));
        const foundry = join(dirname(python), script);
        const metadata = yield* run(['cargo', 'metadata', '--no-deps', '--format-version', '1'], { cwd: context.workspace }).pipe(Effect.flatMap(({ stdout }) => Schema.decodeEffect(CargoMetadata)(stdout)));
        const derang = yield* Array.findFirst(metadata.packages, ({ name }) => name === DERANG.crate).pipe(Effect.fromOption(() => BenchmarkError.of({ _tag: 'Missing', expected: `${DERANG.crate} in cargo metadata` }, DERANG.crate)));
        yield* run(['cargo', 'build', '--profile', DERANG.profile, '--package', derang.name], { cwd: context.workspace });
        const invocation = yield* fs.readFileString(join(INPUTS, 'pre-invocation.json')).pipe(Effect.flatMap(Schema.decodeEffect(Invocation)));
        const binary = join(metadata.target_directory, DERANG.profile, derang.name);
        const guarded = {
            setup: `${yield* Effect.fromResult(CommandLine.join(['jq', '--arg', 'root', session.scratch, '.artifactDirectoryPath = $root', join(INPUTS, 'pre-invocation.json')]))} > pre-invocation.json`,
            prepare: 'rm -rf scratch',
            input: 'pre-invocation.json',
            runs: RUNS,
            oracle: (_: string, name: string) =>
                fs.readFileString(join(session.scratch, 'scratch/.orchestrate_guard', `model_${invocation.conversationId}.json`)).pipe(
                    Effect.mapError(BenchmarkError.from({ _tag: 'Missing', expected: `state file of conversation ${invocation.conversationId}` }, name)),
                    Effect.flatMap(BenchmarkError.decode(GuardState, name)),
                    Effect.filterOrFail(
                        ({ initial }) => initial === invocation.modelName,
                        ({ initial }) => BenchmarkError.of({ _tag: 'Mismatch', field: 'initial model', expected: invocation.modelName, actual: initial }, name),
                    ),
                    Effect.asVoid,
                ),
        };
        return yield* session.measure([
            {
                name: 'foundry/version',
                argv: [foundry, '--version'],
                runs: RUNS,
                profile: { PYTHONPROFILEIMPORTTIME: '1' },
                oracle: (output, name) =>
                    Effect.succeed(output.trim()).pipe(
                        Effect.filterOrFail(
                            (actual) => actual === version,
                            (actual) => BenchmarkError.of({ _tag: 'Mismatch', field: 'version', expected: version, actual }, name),
                        ),
                        Effect.asVoid,
                    ),
            },
            {
                name: 'foundry/help',
                argv: [foundry, '--help'],
                runs: RUNS,
                profile: { PYTHONPROFILEIMPORTTIME: '1' },
                oracle: (output, name) =>
                    Array.match(
                        commands.filter((command) => !output.includes(command)),
                        { onEmpty: () => Effect.void, onNonEmpty: (missing) => Effect.fail(BenchmarkError.of({ _tag: 'Mismatch', field: 'commands', expected: commands.join(', '), actual: `missing ${missing.join(', ')}` }, name)) },
                    ),
            },
            {
                name: 'derang/initialize',
                argv: [binary, '--folder', session.scratch],
                input: join(INPUTS, 'initialize.jsonl'),
                runs: RUNS,
                oracle: (output, name) =>
                    answered(output, { id: 1, schema: Initialized, name }).pipe(
                        Effect.filterOrFail(
                            ({ serverInfo }) => serverInfo.name === derang.name && serverInfo.version === derang.version,
                            ({ serverInfo }) => BenchmarkError.of({ _tag: 'Mismatch', field: 'serverInfo', expected: `${derang.name} ${derang.version}`, actual: `${serverInfo.name} ${serverInfo.version}` }, name),
                        ),
                        Effect.asVoid,
                    ),
            },
            { name: 'derang/tools-list', argv: [binary, '--folder', session.scratch], input: join(INPUTS, 'tools-list.jsonl'), runs: RUNS, oracle: (output, name) => Effect.asVoid(answered(output, { id: 2, schema: Listed, name })) },
            { name: 'orchestrate-guard/pre-invocation/runner=uv', argv: ['uv', 'run', '--quiet', '--locked', '--script', guard, 'pre-invocation'], ...guarded },
            { name: 'orchestrate-guard/pre-invocation/runner=python', argv: [interpreter, '-I', guard, 'pre-invocation'], ...guarded },
        ]);
    }, Effect.scoped),
} satisfies Readonly<Record<string, (context: Context) => Effect.Effect<(typeof Suite.Encoded)['benchmarks'], unknown, unknown>>>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { suites };
