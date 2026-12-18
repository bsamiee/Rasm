import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { ServerConfig } from '@rasm/mcp/client/server-config.node';
import { Effect, FileSystem, Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(ServerConfig, () => {
    it.live(
        'reads a named HTTP server from disk and refuses a stdio-only entry as a URL',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const file = yield* fs.makeTempFileScoped({ suffix: '.json' });
            yield* fs.writeFileString(file, '{"mcpServers":{"notes":{"url":"http://localhost:8123/mcp","headers":{"x-fixture":"local"}},"draft":{"command":"echo","args":["draft"]}}}');
            const config = yield* ServerConfig.read(pathToFileURL(file));
            const url = yield* ServerConfig.serverUrl(pathToFileURL(file), 'notes');
            const absent = yield* Effect.flip(ServerConfig.serverUrl(pathToFileURL(file), 'draft'));
            assert.deepStrictEqual([url.href, config.mcpServers['notes']?.headers, config.mcpServers['draft']?.url], ['http://localhost:8123/mcp', { 'x-fixture': 'local' }, Option.none()]);
            assert.deepInclude(absent, { _tag: 'SearchError', reason: { _tag: 'Missing' }, query: Option.some('draft'), candidates: ['notes'] });
        }, Effect.provide(layer)),
    );
});
