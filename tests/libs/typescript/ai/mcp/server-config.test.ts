import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ServerConfig } from '@rasm/mcp/server-config';
import { Effect, FileSystem } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const written = FileSystem.FileSystem.use((fs) =>
    fs.makeTempFileScoped({ prefix: 'mcp config ', suffix: '.json' }).pipe(
        Effect.tap((file) => fs.writeFileString(file, '{"mcpServers":{"notes":{"url":"http://localhost:8123/mcp?set=ink%20blue","headers":{"x-sample":"local"}},"draft":{"command":"echo","args":["draft notes"]},"socket":{"type":"ws","port":8124}}}')),
        Effect.map(pathToFileURL),
    ),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('server configuration', (methods) => {
    methods.effect(
        'reads an HTTP server and a stdio server from a path its URL percent-encodes',
        Effect.fnUntraced(function* () {
            const file = yield* written;
            assert.include(file.href, '%20');
            const config = yield* ServerConfig.read(file);
            const [url, notes, draft] = yield* Effect.all([config.url('notes'), config.server('notes'), config.server('draft')]);
            assert.strictEqual(url.href, 'http://localhost:8123/mcp?set=ink%20blue');
            assert.deepStrictEqual(
                [notes, draft],
                [
                    { url, headers: { 'x-sample': 'local' } },
                    { command: 'echo', args: ['draft notes'] },
                ],
            );
        }),
    );

    methods.effect.each([
        { asked: 'the URL of a server started by a command', name: 'draft', refusal: (config: ServerConfig, name: string) => Effect.flip(config.url(name)), subject: 'URL of an MCP server', candidates: ['notes'] },
        { asked: 'the URL of an entry of an unknown kind', name: 'socket', refusal: (config: ServerConfig, name: string) => Effect.flip(config.url(name)), subject: 'URL of an MCP server', candidates: ['notes'] },
        { asked: 'an entry of an unknown kind', name: 'socket', refusal: (config: ServerConfig, name: string) => Effect.flip(config.server(name)), subject: 'MCP server', candidates: ['notes', 'draft'] },
        { asked: 'a server the file does not hold', name: 'absent', refusal: (config: ServerConfig, name: string) => Effect.flip(config.server(name)), subject: 'MCP server', candidates: ['notes', 'draft'] },
    ])(
        'refuses $asked, naming the file, the entry and those that fit',
        Effect.fnUntraced(function* ({ name, refusal, subject, candidates }) {
            const config = yield* Effect.flatMap(written, ServerConfig.read);
            assert.deepInclude(yield* refusal(config, name), { _tag: 'SearchError', reason: { _tag: 'Missing' }, subject: `${subject} in ${config.file}`, query: name, candidates });
        }),
    );
});
