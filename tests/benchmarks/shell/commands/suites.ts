import { join } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { CommandSession } from '@rasm/testing/bench/command';
import { Array, Effect, FileSystem, Record, Schema, String } from 'effect';
import { CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

type Context = Parameters<typeof CommandSession.open>[0] & { readonly workspace: string };
type Expansions = Parameters<Parameters<Effect.Success<ReturnType<typeof CommandSession.open>>['measure']>[0][number]['oracle']>[0];

// --- [CONSTANTS] -----------------------------------------------------------------------

const INPUTS = join(import.meta.dirname, 'inputs');
const COMMANDS = 'products/cli/foundry/_cli.py';
const FOUNDRY = { binary: '.venv/bin/foundry', distribution: 'rasm-foundry' } as const;
const DERANG = { crate: 'derang', profile: 'dist' } as const;
const SCAN = { copies: ['1', '4', '16'] } as const;
const PLANS = ['typescript', 'cpp'] as const;
const RUNS = { short: 30, long: 10 } as const;
const PROJECTS = /'--projects=(?<projects>[^']*)'/u;
const COMMAND_ROW = /^\s+\("(?<command>\w+)", "/gmu;

// --- [MODELS] --------------------------------------------------------------------------

const CargoMetadata = Schema.fromJsonString(Schema.Struct({ target_directory: Schema.NonEmptyString, packages: Schema.Array(Schema.Struct({ name: Schema.NonEmptyString, version: Schema.NonEmptyString })) }));
const Invocation = Schema.fromJsonString(Schema.Struct({ conversationId: Schema.NonEmptyString, modelName: Schema.NonEmptyString }));
const GuardState = Schema.fromJsonString(Schema.Struct({ initial: Schema.String }));
const Graph = Schema.fromJsonString(Schema.Struct({ graph: Schema.Struct({ nodes: Schema.Record(Schema.String, Schema.Unknown) }) }));
const Messages = Schema.Struct({ id: Schema.optionalKey(Schema.Int), result: Schema.optionalKey(Schema.Unknown) }).pipe(Schema.fromJsonString, Schema.Array);
const Initialized = Schema.Struct({ serverInfo: Schema.Struct({ name: Schema.String, version: Schema.String }) });
const Scanned = Schema.Struct({ copies: Schema.FiniteFromString });
const Listed = Schema.Struct({ tools: Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString, inputSchema: Schema.Struct({ type: Schema.Literal('object') }) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const quoted = (words: readonly [string, ...string[]]) => Effect.fromResult(CommandLine.join(words));
const answered = <S extends Schema.Decoder<unknown>>(output: string, { id, schema, name }: { readonly id: number; readonly schema: S; readonly name: string }) =>
    Schema.decodeEffect(Messages)(output.split('\n').filter(String.isNonEmpty)).pipe(
        Effect.flatMap((messages) => Array.findFirst(messages, (message) => message.id === id).pipe(Effect.fromOption(() => NxError.of({ _tag: 'Missing', expected: `JSON-RPC response ${id}` }, name)))),
        Effect.flatMap(({ result }) => Schema.decodeUnknownEffect(schema)(result)),
        Effect.mapError(NxError.from({ _tag: 'Undecodable' }, name)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const suites = {
    startup: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const session = yield* CommandSession.open(context);
        const guard = join(context.workspace, 'plugins/antigravity/orchestrate/hooks/orchestrate_guard.py');
        const foundry = join(context.workspace, FOUNDRY.binary);
        const interpreter = yield* run(['uv', 'python', 'find', '--script', guard], { cwd: context.workspace }).pipe(Effect.map(({ stdout }) => stdout.trim()));
        const version = yield* run(['uv', 'version', '--package', FOUNDRY.distribution, '--short'], { cwd: context.workspace }).pipe(Effect.map(({ stdout }) => stdout.trim()));
        const metadata = yield* run(['cargo', 'metadata', '--no-deps', '--format-version', '1'], { cwd: context.workspace }).pipe(Effect.flatMap(({ stdout }) => Schema.decodeEffect(CargoMetadata)(stdout)));
        const derang = yield* Array.findFirst(metadata.packages, ({ name }) => name === DERANG.crate).pipe(Effect.fromOption(() => NxError.of({ _tag: 'Missing', expected: `${DERANG.crate} in cargo metadata` }, DERANG.crate)));
        yield* run(['cargo', 'build', '--profile', DERANG.profile, '--package', derang.name], { cwd: context.workspace });
        const commands = Array.fromIterable((yield* fs.readFileString(join(context.workspace, COMMANDS))).matchAll(COMMAND_ROW))
            .flatMap((hit) => Array.fromNullishOr(hit.groups?.['command']))
            .filter(String.isNonEmpty);
        const invocation = yield* fs.readFileString(join(INPUTS, 'pre-invocation.json')).pipe(Effect.flatMap(Schema.decodeEffect(Invocation)));
        const binary = join(metadata.target_directory, DERANG.profile, derang.name);
        const guarded = {
            setup: `${yield* quoted(['jq', '--arg', 'root', session.scratch, '.artifactDirectoryPath = $root', join(INPUTS, 'pre-invocation.json')])} > pre-invocation.json`,
            prepare: 'rm -rf scratch',
            input: 'pre-invocation.json',
            runs: RUNS.short,
            oracle: (_: Expansions, name: string) =>
                fs.readFileString(join(session.scratch, 'scratch/.orchestrate_guard', `model_${invocation.conversationId}.json`)).pipe(
                    Effect.flatMap(Schema.decodeEffect(GuardState)),
                    Effect.mapError(NxError.from({ _tag: 'Missing', expected: `state file of conversation ${invocation.conversationId}` }, name)),
                    Effect.filterOrFail(
                        ({ initial }) => initial === invocation.modelName,
                        ({ initial }) => NxError.of({ _tag: 'Mismatch', field: 'initial model', expected: invocation.modelName, actual: initial }, name),
                    ),
                    Effect.asVoid,
                ),
        };
        return yield* session.measure(
            [
                {
                    name: 'foundry/version',
                    argv: [foundry, '--version'],
                    runs: RUNS.short,
                    profile: { PYTHONPROFILEIMPORTTIME: '1' },
                    oracle: (expansions, name) =>
                        Effect.forEach(
                            expansions,
                            ({ output }) => Effect.filterOrFail(Effect.succeed(output.trim()), (actual) => actual === version, (actual) => NxError.of({ _tag: 'Mismatch', field: 'version', expected: version, actual }, name)),
                            { discard: true },
                        ),
                },
                {
                    name: 'foundry/help',
                    argv: [foundry, '--help'],
                    runs: RUNS.short,
                    profile: { PYTHONPROFILEIMPORTTIME: '1' },
                    oracle: (expansions, name) =>
                        Effect.forEach(
                            expansions,
                            ({ output }) =>
                                Array.match(
                                    commands.filter((command) => !output.includes(command)),
                                    {
                                        onEmpty: () => (commands.length > 0 ? Effect.void : Effect.fail(NxError.of({ _tag: 'Missing', expected: `rows of ${COMMANDS}` }, name))),
                                        onNonEmpty: (missing) => Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'commands', expected: commands.join(', '), actual: `missing ${missing.join(', ')}` }, name)),
                                    },
                                ),
                            { discard: true },
                        ),
                },
                {
                    name: 'derang/initialize',
                    argv: [binary, '--folder', session.scratch],
                    input: join(INPUTS, 'initialize.jsonl'),
                    runs: RUNS.short,
                    oracle: (expansions, name) =>
                        Effect.forEach(
                            expansions,
                            ({ output }) =>
                                answered(output, { id: 1, schema: Initialized, name }).pipe(
                                    Effect.filterOrFail(
                                        ({ serverInfo }) => serverInfo.name === derang.name && serverInfo.version === derang.version,
                                        ({ serverInfo }) => NxError.of({ _tag: 'Mismatch', field: 'serverInfo', expected: `${derang.name} ${derang.version}`, actual: `${serverInfo.name} ${serverInfo.version}` }, name),
                                    ),
                                ),
                            { discard: true },
                        ),
                },
                {
                    name: 'derang/tools-list',
                    argv: [binary, '--folder', session.scratch],
                    input: join(INPUTS, 'tools-list.jsonl'),
                    runs: RUNS.short,
                    oracle: (expansions, name) => Effect.forEach(expansions, ({ output }) => answered(output, { id: 2, schema: Listed, name }), { discard: true }),
                },
                { name: 'orchestrate-guard/pre-invocation/runner=uv', argv: ['uv', 'run', '--quiet', '--locked', '--script', guard, 'pre-invocation'], ...guarded },
                { name: 'orchestrate-guard/pre-invocation/runner=python', argv: [interpreter, '-I', guard, 'pre-invocation'], ...guarded },
            ],
            'startup',
        );
    }, Effect.scoped),
    ci: Effect.fnUntraced(function* (context: Context) {
        const fs = yield* FileSystem.FileSystem;
        const session = yield* CommandSession.open(context);
        const graph = join(INPUTS, 'graph.json');
        const { graph: snapshot } = yield* fs.readFileString(graph).pipe(Effect.flatMap(Schema.decodeEffect(Graph)));
        const nodes = Record.size(snapshot.nodes);
        const setup = [`${yield* quoted(['jq', '-c', '--argjson', 'k', '{copies}', '-f', join(INPUTS, 'scale.jq'), graph])} > graph-{copies}.json`, `${yield* quoted(['jq', '-c', '-f', join(INPUTS, 'affected.jq'), 'graph-{copies}.json'])} > affected-{copies}.json`].join(' && ');
        const plans = yield* Effect.forEach(PLANS, (plan) => fs.readFileString(join(INPUTS, `plan-${plan}.json`)).pipe(Effect.map((text) => [plan, text] as const)));
        return yield* session.measure(
            [
                {
                    name: 'ci/parse/copies={copies}',
                    argv: ['jq', '.graph.nodes | length', 'graph-{copies}.json'],
                    parameters: SCAN,
                    setup,
                    runs: RUNS.long,
                    oracle: (expansions, name) =>
                        Effect.forEach(
                            expansions,
                            ({ values, output }) =>
                                Schema.decodeUnknownEffect(Scanned)(values).pipe(
                                    Effect.mapError(NxError.from({ _tag: 'Undecodable' }, name)),
                                    Effect.filterOrFail(
                                        ({ copies }) => output.trim() === `${nodes * copies}`,
                                        ({ copies }) => NxError.of({ _tag: 'Mismatch', field: `projects at copies ${copies}`, expected: `${nodes * copies}`, actual: output.trim() }, name),
                                    ),
                                ),
                            { discard: true },
                        ),
                },
                ...plans.map(([plan, text]) => ({
                    name: `ci/runs/plan=${plan}/copies={copies}`,
                    argv: ['jq', '-r', '-L', join(context.workspace, '.github'), '--slurpfile', 'affected', 'affected-{copies}.json', 'include "ci"; runs($ENV.NX_PLAN | fromjson; $affected[0].affected | keys_unsorted; "")', 'graph-{copies}.json'] as const,
                    parameters: SCAN,
                    setup,
                    variables: { NX_PLAN: text, RUNNER_OS: 'Linux', RUNNER_TEMP: session.scratch },
                    runs: RUNS.long,
                    oracle: (expansions: Expansions, name: string) =>
                        Effect.forEach(expansions, ({ values, output }) =>
                            Schema.decodeUnknownEffect(Scanned)(values).pipe(
                                Effect.map(({ copies }) => {
                                    const batches = output.split('\n').flatMap((line) => Array.fromNullishOr(PROJECTS.exec(line)?.groups?.['projects']).map((listed) => listed.split(',')));
                                    return { copies, projects: new Set(batches.flat()).size, repeats: batches.some((batch) => new Set(batch).size !== batch.length) };
                                }),
                            ),
                        ).pipe(
                            Effect.mapError(NxError.from({ _tag: 'Undecodable' }, name)),
                            Effect.flatMap((counted) => {
                                const base = Array.headNonEmpty(counted);
                                return Effect.forEach(
                                    counted,
                                    ({ copies, projects, repeats }) =>
                                        Effect.succeed(projects).pipe(
                                            Effect.filterOrFail(
                                                () => !repeats,
                                                () => NxError.of({ _tag: 'Mismatch', field: `batches at copies ${copies}`, expected: 'each project once per batch', actual: 'a repeated project' }, name),
                                            ),
                                            Effect.filterOrFail(
                                                (count) => base.projects > 0 && count * base.copies === base.projects * copies,
                                                (count) => NxError.of({ _tag: 'Mismatch', field: `projects at copies ${copies}`, expected: `${(base.projects / base.copies) * copies}`, actual: `${count}` }, name),
                                            ),
                                        ),
                                    { discard: true },
                                );
                            }),
                        ),
                })),
            ],
            'ci',
        );
    }, Effect.scoped),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { suites };
