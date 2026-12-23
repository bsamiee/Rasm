import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Cli } from '@rasm/mcp/cli.node';
import { ConfigProvider, Effect, FileSystem, Layer, Option, Path, Schema, Stdio } from 'effect';
import { CliError } from 'effect/cli';
import { Host } from 'effect/net';
import { TestConsole, TestTerminal } from 'effect/testing';
import { SampleServer } from '#/sample-server';

// --- [OPERATIONS] ----------------------------------------------------------------------

const printed = (args: readonly string[], address: Option.Option<Host.HostPort> = Option.none()) =>
    Cli.serve({ manifest: { identifier: 'test.sample', version: '1.2.3', description: 'Sample MCP CLI' }, instructions: [], settings: [], address, descriptors: Option.none(), gracefulShutdownTimeout: Option.none(), provider: ConfigProvider.fromEnvRecord({}), app: Layer.empty, ending: Effect.never }).pipe(
        Effect.andThen(TestConsole.logLines),
        Effect.flatMap(Schema.decodeUnknownEffect(Schema.Array(Schema.String))),
        Effect.map((lines) => lines.flatMap((line) => line.split('\n'))),
        Effect.provide([Stdio.layerTest({ args: Effect.succeed(args) }), TestConsole.layer, TestTerminal.layer()]),
    );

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
            const help = (yield* printed(['call', '--help'], Option.some(yield* Effect.fromResult(Host.hostPortFromString(host))))).join('\n');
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
            assert.isTrue(Option.isSome(SampleServer.issued(opening)));
            assert.deepStrictEqual([text, path.resolveWithin(results, path.relative(results, saved)), path.extname(saved), rest], ['Multiple content types test:', Option.some(saved), '.png', ['{"test":"data","value":123}']]);
            assert.deepStrictEqual(yield* fs.readFile(saved), Uint8Array.fromBase64(SampleServer.PNG));
        }),
    );

    methods.effect(
        'continues the handle a flag names, and prints no new one',
        Effect.fnUntraced(function* () {
            const { host } = yield* SampleServer.listen;
            const [opening] = yield* printed(['call', 'test_simple_text', '--listen', host]);
            const handle = yield* Effect.fromOption(SampleServer.issued(opening));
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
