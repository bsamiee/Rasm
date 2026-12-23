import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ServerConfig } from '@rasm/mcp/client/server-config.node';
import { Effect, FileSystem, Option } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const written = FileSystem.FileSystem.use((fs) =>
    fs.makeTempFileScoped({ prefix: 'mcp config ', suffix: '.json' }).pipe(
        Effect.tap((file) => fs.writeFileString(file, '{"mcpServers":{"notes":{"url":"http://localhost:8123/mcp?set=ink%20blue","headers":{"x-sample":"local"}},"draft":{"command":"echo","args":["draft notes"]}}}')),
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
            const { mcpServers } = yield* ServerConfig.read(file);
            const url = yield* ServerConfig.serverUrl(file, 'notes');
            assert.deepStrictEqual([url.href, mcpServers['notes']?.headers, mcpServers['draft']], ['http://localhost:8123/mcp?set=ink%20blue', { 'x-sample': 'local' }, { url: Option.none(), command: 'echo', args: ['draft notes'] }]);
        }),
    );

    methods.effect.each(['draft', 'unknown'])(
        'refuses %s, an entry without a URL, naming the servers that hold one',
        Effect.fnUntraced(function* (name) {
            const refused = yield* Effect.flip(ServerConfig.serverUrl(yield* written, name));
            assert.deepInclude(refused, { _tag: 'SearchError', reason: { _tag: 'Missing' }, query: Option.some(name), candidates: ['notes'] });
        }),
    );
});
