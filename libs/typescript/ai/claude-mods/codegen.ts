import { dirname, join } from 'node:path';
import { runProcess } from '@rasm/process/run';
import { Effect, FileSystem, Record } from 'effect';
import { PluginLayout } from '#/plugin/layout';

// --- [OPERATIONS] ----------------------------------------------------------------------

const declarations = Effect.fnUntraced(function* ({ program }: { readonly program: string }, folder: string) {
    const fs = yield* FileSystem.FileSystem;
    const plugin = join(folder, 'plugin');
    const module = join(dirname(PluginLayout.hooks), 'register.js');
    yield* Effect.forEach(
        Record.toEntries({ [PluginLayout.manifest]: '{ "name": "declarations" }', [PluginLayout.hooks]: '{ "modules": ["./register.js"] }', [module]: 'export function register() {}\n' }),
        ([file, text]) => Effect.andThen(fs.makeDirectory(dirname(join(plugin, file)), { recursive: true }), fs.writeFileString(join(plugin, file), text)),
        { discard: true },
    );
    yield* runProcess([join(program, 'bin', 'claude'), '--init-only', '--plugin-dir', plugin, '--strict-mcp-config', '--setting-sources', ''], { cwd: folder, env: { CLAUDE_CONFIG_DIR: folder, CLAUDE_CODE_PLUGIN_DIR_WATCH: '1' } });
    return yield* Effect.all(Record.map({ 'index.d.ts': PluginLayout.module, 'tools.d.ts': 'claude-code-tools' }, (name) => fs.readFileString(join(plugin, PluginLayout.types, name, 'index.d.ts'))));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { 'claude-code': { sources: { program: { package: 'claude-code', inputs: ['flake'] } }, make: declarations } };
