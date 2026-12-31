import { dirname, join } from 'node:path';
import { measureCommands } from '@rasm/bench/measure-commands';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Option, Schema, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const DERANG = { crate: 'derang', profile: 'dist' } as const;
const INPUTS = join(import.meta.dirname, 'inputs');
const RUNS = 30;

// --- [TYPES] ---------------------------------------------------------------------------

const CargoMetadata = Schema.fromJsonString(Schema.Struct({ target_directory: Schema.NonEmptyString, packages: Schema.Array(Schema.Struct({ ...Struct.Record(['name', 'version'], Schema.NonEmptyString), targets: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, kind: Schema.Array(Schema.String) })) })) }));
const ConsoleScript = Schema.fromJsonString(Schema.Struct({ script: Schema.NonEmptyString, version: Schema.NonEmptyString, commands: Schema.NonEmptyArray(Schema.NonEmptyString) }));
const GuardState = Schema.fromJsonString(Schema.Struct({ initial: Schema.String }));
const InitializeResult = Schema.Struct({ serverInfo: Schema.Struct(Struct.Record(['name', 'version'], Schema.String)) });
const Invocation = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct(Struct.Record(['conversationId', 'modelName'], Schema.NonEmptyString)), [Schema.Record(Schema.String, Schema.Unknown)]));
const ListToolsResult = Schema.Struct({ tools: Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString, inputSchema: Schema.Struct({ type: Schema.Literal('object') }) })) });
const Messages = Schema.Struct({ id: Schema.optionalKey(Schema.Int), result: Schema.optionalKey(Schema.Unknown) }).pipe(Schema.fromJsonString, Schema.Array);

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
                const python = join(context.workspace, '.venv/bin/python');
                const { script, version, commands } = yield* runProcess(
                    [
                        python,
                        '-I',
                        '-c',
                        'import json; from importlib.metadata import distribution; held = distribution("rasm-foundry"); (script,) = held.entry_points.select(group="console_scripts"); print(json.dumps({"script": script.name, "version": held.version, "commands": [name for name in script.load() if not name.startswith("-")]}))',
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
                const operation = 'pre-invocation';
                const invocation = yield* fs.readFileString(join(INPUTS, `${operation}.json`)).pipe(Effect.flatMap(Schema.decodeEffect(Invocation)));
                const input = join(scratch, `${operation}.json`);
                yield* Schema.encodeEffect(Invocation)({ ...invocation, artifactDirectoryPath: scratch }).pipe(Effect.flatMap((text) => fs.writeFileString(input, text)));
                const argv: readonly [string, ...string[]] = [join(metadata.target_directory, DERANG.profile, derang.name), '--folder', scratch];
                const profile = { PYTHONPROFILEIMPORTTIME: '1' };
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
                        profile,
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
                        profile,
                        verify: (output, name) =>
                            Array.match(
                                commands.filter((command) => !output.includes(command)),
                                { onEmpty: () => Effect.void, onNonEmpty: (missing) => Effect.fail(BenchmarkError.of({ _tag: 'Mismatch', field: 'commands', expected: commands.join(', '), actual: `missing ${missing.join(', ')}` }, name)) },
                            ),
                    },
                    {
                        name: 'derang/initialize',
                        argv,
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
                    { name: 'derang/tools-list', argv, input: join(INPUTS, 'tools-list.jsonl'), runs: RUNS, verify: (output, name) => Effect.asVoid(decodeResult(output, { id: 2, schema: ListToolsResult, name })) },
                    { name: `orchestrate-guard/${operation}`, argv: [guard, operation], ...guarded },
                ];
            }),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { suites };
