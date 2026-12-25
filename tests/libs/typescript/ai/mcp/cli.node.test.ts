import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Cli } from '@rasm/mcp/cli.node';
import { Array, type Cause, ConfigProvider, Effect, FileSystem, Filter, Formatter, Layer, Option, Path, Queue, Schema, Stdio, Stream, Struct } from 'effect';
import { McpClient, McpProtocol } from 'effect/ai';
import { CliError } from 'effect/cli';
import { FetchHttpClient, HttpClient, HttpClientRequest } from 'effect/http';
import { Host } from 'effect/net';
import { ChildProcess } from 'effect/process';
import { TestConsole, TestTerminal } from 'effect/testing';
import { SampleServer } from '#/sample-server';

// --- [VALUES] --------------------------------------------------------------------------

const PROGRAM = fileURLToPath(import.meta.resolve('#/sample-program'));
const META = { 'io.modelcontextprotocol/protocolVersion': '2026-07-28', 'io.modelcontextprotocol/clientCapabilities': {}, 'io.modelcontextprotocol/clientInfo': { name: 'sample-client', version: '1.0.0' } } as const;
const LISTEN = { jsonrpc: '2.0', id: 1, method: 'subscriptions/listen', params: { notifications: { toolsListChanged: true }, _meta: META } } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const printed = (args: readonly string[], address?: Host.HostPort) =>
    Cli.serve({ identifier: 'test.sample', version: '1.2.3', description: 'Sample MCP CLI', address, configProvider: ConfigProvider.fromEnvRecord({}), registrations: Layer.empty }).pipe(
        Effect.andThen(TestConsole.logLines),
        Effect.flatMap(Schema.decodeUnknownEffect(Schema.Array(Schema.String))),
        Effect.map((lines) => lines.flatMap((line) => line.split('\n'))),
        Effect.provide([Stdio.layerTest({ args: Effect.succeed(args) }), TestConsole.layer, TestTerminal.layer()]),
    );
const readRecord = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ body: Schema.String })));
const listeningAt = Filter.fromPredicateOption((line: string) =>
    readRecord(line).pipe(
        Option.flatMapNullishOr(({ body }) => /^Listening on (?<url>\S+)/v.exec(body)?.groups?.['url']),
        Option.map((url) => new URL(url)),
    ),
);

// --- [FIXTURES] ------------------------------------------------------------------------

const Progress = Schema.fromJsonString(Schema.Struct({ method: Schema.Literal('notifications/progress') }));
const Answer = Schema.fromJsonString(Schema.Struct({ result: Schema.Struct({ content: Schema.Tuple([Schema.Struct({ text: Schema.String }), Schema.Struct({ text: Schema.String })]) }) }));
const Interrupted = Schema.fromJsonString(Schema.Struct({ notices: Schema.Tuple([Schema.Struct({ finished: Schema.Struct({ call: Schema.Int, tool: Schema.String, interrupted: Schema.Literal(true) }) })]) }));

const folders = Effect.gen(function* () {
    const [path, root] = yield* Effect.all([Path.Path, FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped())]);
    return { output: path.join(root, 'output'), state: path.join(root, 'state') };
});
const program = ({ output, state }: Effect.Success<typeof folders>, args: readonly string[] = [], env: Readonly<Record<string, string>> = {}) => ChildProcess.make(process.execPath, [PROGRAM, '--output-dir', output, '--state-dir', state, ...args], { env: { SAMPLE_LOG_TARGET: 'stderr', ...env }, extendEnv: true });
const running = Effect.fnUntraced(function* (directories: Effect.Success<typeof folders>, env?: Readonly<Record<string, string>>) {
    const child = yield* program(directories, ['--listen', '127.0.0.1:0'], env);
    const lines = child.stderr.pipe(Stream.decodeText, Stream.splitLines);
    const { host } = yield* lines.pipe(Stream.filterMap(listeningAt), Stream.runHead, Effect.flatMap(Effect.fromOption), (url) => SampleServer.withDeadline(url, 'the program states no address'));
    return { child, host };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('call command', (methods) => {
    methods.effect(
        'refuses a call without a server address, and its help names the flag that sets one',
        Effect.fnUntraced(function* () {
            const refused = yield* Effect.flip(printed(['call', 'test_simple_text']));
            assertInstanceOf(refused, CliError.UserError);
            assert.strictEqual(refused.message, 'No server address, set --listen');
            assert.include((yield* printed(['call', '--help'])).join('\n'), 'No server address, set --listen');
        }),
    );

    methods.effect(
        'lists in its help the tools of the server at the default address, hidden ones left out',
        Effect.fnUntraced(function* () {
            const { host } = yield* SampleServer.listen;
            const help = (yield* printed(['call', '--help'], yield* Effect.fromResult(Host.hostPortFromString(host)))).join('\n');
            assert.include(help, 'TOOLS');
            assert.include(help, 'test_simple_text');
            assert.notInclude(help, 'test_hidden');
        }),
    );

    methods.effect(
        'prints text blocks in order and, in place of a binary block, the path of a file under the output folder holding its bytes',
        Effect.fnUntraced(function* () {
            const [fs, path, { host }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, SampleServer.listen]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const [opening, text, saved = '', ...rest] = yield* printed(['call', 'test_multiple_content_types', '--listen', host, '--output-dir', folder]);
            const results = path.join(folder, 'sample', 'results');
            assert.isTrue(Option.isSome(SampleServer.readHandle(opening)));
            assert.deepStrictEqual([text, path.resolveWithin(results, path.relative(results, saved)), path.extname(saved), rest], ['Multiple content types test:', Option.some(saved), '.png', ['{"test":"data","value":123}']]);
            assert.deepStrictEqual(yield* fs.readFile(saved), Uint8Array.fromBase64(SampleServer.PNG));
        }),
    );

    methods.effect(
        'continues the handle a flag names, and prints no new one',
        Effect.fnUntraced(function* () {
            const { host } = yield* SampleServer.listen;
            const [opening] = yield* printed(['call', 'test_simple_text', '--listen', host]);
            const handle = yield* Effect.fromOption(SampleServer.readHandle(opening));
            assert.deepStrictEqual(yield* printed(['call', 'test_value', String.raw`{"value":"kept \u03bb"}`, '--handle', handle, '--listen', host]), ['kept λ']);
        }),
    );

    methods.effect(
        'fails with the text of an error result',
        Effect.fnUntraced(function* () {
            const { host } = yield* SampleServer.listen;
            const refused = yield* Effect.flip(printed(['call', 'test_error_handling', '--listen', host]));
            assertInstanceOf(refused, CliError.UserError);
            assert.include(refused.message, 'This tool intentionally returns an error for testing');
        }),
    );
});

describe('program in a process of its own', () => {
    it.layer(layer, { excludeTestServices: true, concurrent: true })((methods) => {
        methods.effect(
            'keeps a handle across a restart, ends with code 0 at a signal, and reports the call that signal interrupted',
            Effect.fnUntraced(function* () {
                const directories = yield* folders;
                const handle = yield* Effect.scoped(
                    Effect.gen(function* () {
                        const { child, host } = yield* running(directories);
                        const [opening, count] = yield* printed(['call', 'set_count', '{"count":17}', '--listen', host]);
                        const issued = yield* Effect.fromOption(SampleServer.readHandle(opening));
                        assert.deepStrictEqual([count, yield* printed(['call', 'work', '--handle', issued, '--listen', host])], ['17', ['{"early":{"call":2,"tool":"work","reason":"started"}}']]);
                        yield* child.kill();
                        assert.strictEqual(yield* child.exitCode, 0);
                        return issued;
                    }),
                );
                const { host } = yield* running(directories);
                const [notice, count] = yield* printed(['call', 'get_count', '--handle', handle, '--listen', host]);
                assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Interrupted)(notice), count], [{ notices: [{ finished: { call: 2, tool: 'work', interrupted: true } }] }, '17']);
            }),
        );

        methods.effect(
            'ends an open subscription at a signal, and exits without waiting for its client to leave',
            Effect.fnUntraced(function* () {
                const { child, host } = yield* running(yield* folders);
                const listen = HttpClientRequest.post(`http://${host}/`).pipe(HttpClientRequest.setHeaders({ accept: 'application/json, text/event-stream', 'mcp-protocol-version': META['io.modelcontextprotocol/protocolVersion'], 'mcp-method': LISTEN.method }), HttpClientRequest.bodyJsonUnsafe(LISTEN));
                const response = yield* HttpClient.execute(listen);
                assert.strictEqual(response.status, 200);
                yield* child.kill();
                const [code] = yield* SampleServer.withDeadline(Effect.all([child.exitCode, Stream.runDrain(response.stream)], { concurrency: 'unbounded' }), 'the subscription holds the program');
                assert.strictEqual(code, 0);
            }, Effect.provide(FetchHttpClient.layer)),
        );

        methods.effect(
            'hands its folders to the processes it starts, serves the routes of its application, and exits once its ending completes',
            Effect.fnUntraced(function* () {
                const directories = yield* folders;
                const { child, host } = yield* running(directories);
                const [, output] = yield* printed(['call', 'child_folders', '--listen', host]);
                assert.strictEqual(output, `${directories.output} ${directories.state}`);
                const health = yield* HttpClient.get(`http://${host}/health`).pipe(Effect.flatMap(Struct.get('text')), Effect.provide(FetchHttpClient.layer));
                assert.strictEqual(health, 'up');
                yield* Effect.ignore(printed(['call', 'quit', '--listen', host]));
                assert.strictEqual(yield* SampleServer.withDeadline(child.exitCode, 'the program still runs'), 0);
            }),
        );

        methods.effect(
            'keeps running where its application fails to build, and answers each call with that failure',
            Effect.fnUntraced(function* () {
                const { child, host } = yield* running(yield* folders, { SAMPLE_BROKEN: 'true' });
                const refused = yield* Effect.flip(printed(['call', 'get_count', '--listen', host]));
                assert.include(String(refused), 'sample failed to open');
                assert.isTrue(yield* child.isRunning);
            }),
        );

        methods.effect(
            'serves over stdio where no address is set',
            Effect.fnUntraced(function* () {
                const client = yield* McpClient.make({ name: 'sample-client', version: '1.0.0' }).pipe(Effect.provideServiceEffect(McpClient.Transport, McpClient.stdio({ command: program(yield* folders), protocol: McpProtocol.v2026_07_28 })));
                const tool = yield* client.listTools().pipe(Effect.flatMap((tools) => Effect.fromOption(Array.findFirst(tools, ({ name }) => name === 'set_count'))));
                const [opening, count] = SampleServer.lines(yield* client.callTool({ tool, arguments: { count: 5 } }));
                assert.deepStrictEqual([Option.isSome(SampleServer.readHandle(opening)), count], [true, '5']);
            }),
        );

        methods.effect(
            'exits once its client closes stdin, and reports the call that end interrupted',
            Effect.fnUntraced(function* () {
                const [directories, input] = yield* Effect.all([folders, Queue.unbounded<string, Cause.Done>()]);
                const call = (id: number, name: string, args: Schema.JsonObject) => Queue.offer(input, `${Formatter.formatJson({ jsonrpc: '2.0', id, method: 'tools/call', params: { name, arguments: args, _meta: { ...META, progressToken: id } } })}\n`);
                const child = yield* ChildProcess.make(process.execPath, [PROGRAM, '--output-dir', directories.output, '--state-dir', directories.state], { stdin: Stream.fromQueue(input).pipe(Stream.encodeText), env: { SAMPLE_LOG_TARGET: 'stderr' }, extendEnv: true });
                const answers = yield* child.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.toQueue({ capacity: 'unbounded' }));
                yield* call(1, 'set_count', { count: 17 });
                const { result } = yield* Queue.take(answers).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Answer)));
                const handle = yield* Effect.fromOption(SampleServer.readHandle(result.content[0].text));
                yield* call(2, 'hold', { handle });
                yield* Queue.take(answers).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Progress)));
                yield* Queue.end(input);
                assert.strictEqual(yield* SampleServer.withDeadline(child.exitCode, 'the held call keeps the program running'), 0);
                const { host } = yield* running(directories);
                const [notice, count] = yield* printed(['call', 'get_count', '--handle', handle, '--listen', host]);
                assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Interrupted)(notice), count], [{ notices: [{ finished: { call: 2, tool: 'hold', interrupted: true } }] }, '17']);
            }),
        );

        methods.effect(
            'serves over stdio where the address of its service manager is known and no socket of it was handed over',
            Effect.fnUntraced(function* () {
                const [{ output, state }, { host }] = yield* Effect.all([folders, SampleServer.listen]);
                assert.deepStrictEqual(yield* printed(['--output-dir', output, '--state-dir', state], yield* Effect.fromResult(Host.hostPortFromString(host))), []);
            }),
        );

        methods.effect(
            'warns over stdio that the routes of its application are not served, and exits once its input ends',
            Effect.fnUntraced(function* () {
                const child = yield* ChildProcess.make(process.execPath, [PROGRAM], { stdin: 'ignore', env: { SAMPLE_LOG_TARGET: 'stderr', SAMPLE_OUTPUT_DIR: (yield* folders).output, SAMPLE_STATE_DIR: (yield* folders).state }, extendEnv: true });
                const [logged, code] = yield* Effect.all([child.stderr.pipe(Stream.decodeText, Stream.mkString), child.exitCode], { concurrency: 'unbounded' });
                assert.include(logged, 'stdio serves none of them, set --listen to serve them');
                assert.strictEqual(code, 0);
            }),
        );
    });
});
