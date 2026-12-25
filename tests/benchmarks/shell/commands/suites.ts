import { dirname, join } from 'node:path';
import { measureCommands } from '@rasm/bench/measure-commands';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Option, Schema, String } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const INPUTS = join(import.meta.dirname, 'inputs');
const FOUNDRY = { python: '.venv/bin/python', distribution: 'rasm-foundry' } as const;
const DERANG = { crate: 'derang', profile: 'dist' } as const;
const RUNS = 30;

// --- [TYPES] ---------------------------------------------------------------------------

const CargoMetadata = Schema.fromJsonString(Schema.Struct({ target_directory: Schema.NonEmptyString, packages: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString, targets: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, kind: Schema.Array(Schema.String) })) })) }));
const ConsoleScript = Schema.fromJsonString(Schema.Struct({ script: Schema.NonEmptyString, version: Schema.NonEmptyString, commands: Schema.NonEmptyArray(Schema.NonEmptyString) }));
const Invocation = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ conversationId: Schema.NonEmptyString, modelName: Schema.NonEmptyString }), [Schema.Record(Schema.String, Schema.Unknown)]));
const GuardState = Schema.fromJsonString(Schema.Struct({ initial: Schema.String }));
const Messages = Schema.Struct({ id: Schema.optionalKey(Schema.Int), result: Schema.optionalKey(Schema.Unknown) }).pipe(Schema.fromJsonString, Schema.Array);
const InitializeResult = Schema.Struct({ serverInfo: Schema.Struct({ name: Schema.String, version: Schema.String }) });
const ListToolsResult = Schema.Struct({ tools: Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString, inputSchema: Schema.Struct({ type: Schema.Literal('object') }) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeResult = <S extends Schema.Top & { readonly DecodingServices: never }>(output: string, { id, schema, name }: { readonly id: number; readonly schema: S; readonly name: string }) =>
    Schema.decodeEffect(Messages)(output.split('\n').filter(String.isNonEmpty)).pipe(
        Effect.flatMap((messages) => Effect.fromOption(Array.findFirst(messages, (message) => message.id === id))),
        Effect.flatMap(({ result }) => Schema.decodeUnknownEffect(schema)(result)),
        Effect.mapError(BenchmarkError.from({ _tag: 'Missing', expected: `JSON-RPC response ${id}` }, name)),
    );

// --- [BENCHMARKS] ----------------------------------------------------------------------

const suites = {
    startup: (context: Parameters<typeof measureCommands>[0] & { readonly workspace: string }) =>
        measureCommands(
            context,
            Effect.fnUntraced(function* (scratch) {
                const fs = yield* FileSystem.FileSystem;
                const inside = { cwd: context.workspace, env: context.environment };
                const guard = join(context.workspace, 'plugins/antigravity/orchestrate/hooks/orchestrate_guard.py');
                const python = join(context.workspace, FOUNDRY.python);
                const { script, version, commands } = yield* runProcess(
                    [
                        python,
                        '-I',
                        '-c',
                        `import json; from importlib.metadata import distribution; held = distribution("${FOUNDRY.distribution}"); (script,) = held.entry_points.select(group="console_scripts"); print(json.dumps({"script": script.name, "version": held.version, "commands": [name for name in script.load() if not name.startswith("-")]}))`,
                    ],
                    inside,
                ).pipe(Effect.flatMap(({ stdout }) => Schema.decodeEffect(ConsoleScript)(stdout)));
                const foundry = join(dirname(python), script);
                const metadata = yield* runProcess(['cargo', 'metadata', '--no-deps', '--format-version', '1'], inside).pipe(Effect.flatMap(({ stdout }) => Schema.decodeEffect(CargoMetadata)(stdout)));
                const derang = yield* Array.findFirst(metadata.packages, ({ name }) => name === DERANG.crate).pipe(
                    Option.flatMap((crate) => Array.findFirst(crate.targets, ({ kind }) => kind.includes('bin')).pipe(Option.map(({ name }) => ({ name, version: crate.version })))),
                    Effect.fromOption(() => BenchmarkError.of({ _tag: 'Missing', expected: `binary target of ${DERANG.crate}` }, DERANG.crate)),
                );
                yield* runProcess(['nx', 'build', DERANG.crate, '-c', DERANG.profile], inside);
                const invocation = yield* fs.readFileString(join(INPUTS, 'pre-invocation.json')).pipe(Effect.flatMap(Schema.decodeEffect(Invocation)));
                const input = join(scratch, 'pre-invocation.json');
                yield* Schema.encodeEffect(Invocation)({ ...invocation, artifactDirectoryPath: scratch }).pipe(Effect.flatMap((text) => fs.writeFileString(input, text)));
                const binary = join(metadata.target_directory, DERANG.profile, derang.name);
                const guarded = {
                    prepare: ['rm', '-rf', 'scratch'] as const,
                    input,
                    runs: RUNS,
                    verify: (_: string, name: string) =>
                        fs.readFileString(join(scratch, 'scratch/.orchestrate_guard', `model_${invocation.conversationId}.json`)).pipe(
                            Effect.mapError(BenchmarkError.from({ _tag: 'Missing', expected: `state file of conversation ${invocation.conversationId}` }, name)),
                            Effect.flatMap(Schema.decodeEffect(GuardState)),
                            Effect.filterOrFail(
                                ({ initial }) => initial === invocation.modelName,
                                ({ initial }) => BenchmarkError.of({ _tag: 'Mismatch', field: 'initial model', expected: invocation.modelName, actual: initial }, name),
                            ),
                            Effect.asVoid,
                        ),
                };
                return [
                    {
                        name: 'foundry/version',
                        argv: [foundry, '--version'],
                        runs: RUNS,
                        profile: { PYTHONPROFILEIMPORTTIME: '1' },
                        verify: (output, name) =>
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
                        verify: (output, name) =>
                            Array.match(
                                commands.filter((command) => !output.includes(command)),
                                { onEmpty: () => Effect.void, onNonEmpty: (missing) => Effect.fail(BenchmarkError.of({ _tag: 'Mismatch', field: 'commands', expected: commands.join(', '), actual: `missing ${missing.join(', ')}` }, name)) },
                            ),
                    },
                    {
                        name: 'derang/initialize',
                        argv: [binary, '--folder', scratch],
                        input: join(INPUTS, 'initialize.jsonl'),
                        runs: RUNS,
                        verify: (output, name) =>
                            decodeResult(output, { id: 1, schema: InitializeResult, name }).pipe(
                                Effect.filterOrFail(
                                    ({ serverInfo }) => serverInfo.name === derang.name && serverInfo.version === derang.version,
                                    ({ serverInfo }) => BenchmarkError.of({ _tag: 'Mismatch', field: 'serverInfo', expected: `${derang.name} ${derang.version}`, actual: `${serverInfo.name} ${serverInfo.version}` }, name),
                                ),
                                Effect.asVoid,
                            ),
                    },
                    { name: 'derang/tools-list', argv: [binary, '--folder', scratch], input: join(INPUTS, 'tools-list.jsonl'), runs: RUNS, verify: (output, name) => Effect.asVoid(decodeResult(output, { id: 2, schema: ListToolsResult, name })) },
                    { name: 'orchestrate-guard/pre-invocation', argv: [guard, 'pre-invocation'], ...guarded },
                ];
            }),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { suites };
