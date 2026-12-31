import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { modVite } from '@rasm/claude-mods/plugin/vite.node';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, FileSystem, Path, PathFilter } from 'effect';
import { build } from 'vite';

// --- [FIXTURES] ------------------------------------------------------------------------

const PLUGIN = {
    '.claude-plugin/plugin.json': '{ "name": "painter", "version": "0.0.0", "author": { "name": "Suite" }, "description": "Paints", "types": "./types/index.d.ts" }',
    'hooks/colors.json': '["cobalt", "teal"]',
    'hooks/hooks.json': '{ "modules": ["./nested/register.tsx"] }',
    'hooks/nested/register.tsx': `
import colors from '../colors.json' with { type: 'json' };
import chime from '../../sounds/chime.wav?url';

export const register = (on) => {
    on('session.start', {}, async ($, e, next) => {
        await $.audio.play({ asset: chime });
        return next(e);
    });
    on('ui.render', { component: 'AbovePrompt' }, ($, e) => {
        const { Box, Client, Text } = $.ui.resolve(e);
        return <Box><><Text>{colors.join(' ')}</Text><Client key="swatch" module="./swatch.tsx" /></></Box>;
    });
};
`,
    'hooks/nested/swatch.tsx': 'export default function Swatch() {\n    return <Text>blue</Text>;\n}\n',
    'notes.md': 'Named by nothing',
    'package.json': '{ "files": ["hooks/nested/swatch.tsx", "skills/**"] }',
    'skills/paint/SKILL.md': '---\nname: paint\ndescription: Paints a wall\n---\n\nPaint.\n',
    'sounds/chime.wav': 'RIFF',
    'types/index.d.ts': 'export type Shade = string;\n',
};

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('a plugin as its author builds it', (methods) => {
    methods.effect(
        'holds what the author named and the files its modules read, each where the plugin looks for it',
        Effect.fnUntraced(function* () {
            const [fs, path, root] = yield* Effect.all([FileSystem.FileSystem, Path.Path, temporaryFolder(PLUGIN)]);
            const outDir = path.join(root, 'built');
            yield* Effect.promise(() => build({ configFile: false, root, logLevel: 'silent', build: { outDir }, plugins: [modVite()] }));
            const files = yield* fs.glob(PathFilter.select(['**', PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })], { dot: true }), { root: outDir });
            const chime = files.find((file) => file.endsWith('.wav')) ?? '';
            const code = yield* fs.readFileString(path.join(outDir, 'hooks/nested/register.js'));

            assert.deepStrictEqual(
                files.map((file) => file.replace(/-[\w\-]{8}(?=\.\w+$)/v, '-<hash>')),
                ['.claude-plugin/plugin.json', 'assets/chime-<hash>.wav', 'hooks/colors.json-<hash>.js', 'hooks/hooks.json', 'hooks/nested/register.js', 'hooks/nested/swatch.tsx', 'skills/paint/SKILL.md', 'types/index.d.ts'],
            );
            assert.match(code, new RegExp(`["'\`]${RegExp.escape(chime)}["'\`]`, 'v'));
            assert.notInclude(code, root);
        }),
    );
});
