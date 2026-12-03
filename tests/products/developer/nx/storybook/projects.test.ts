import { createNodes } from '@rasm/nx-storybook';
import { describe, expect } from 'vitest';
import { it } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('projects the Storybook targets join', () => {
    it('infers a project only where a project.json or a package.json the workspaces list sits beside .storybook', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'apps/listed/package.json': '{"name":"listed"}',
                'apps/listed/.storybook/main.ts': 'export default { stories: [] };\n',
                'tools/marked/project.json': '{"name":"marked"}',
                'tools/marked/.storybook/main.ts': 'export default { stories: [] };\n',
                'tools/unlisted/package.json': '{"name":"unlisted"}',
                'tools/unlisted/.storybook/main.ts': 'export default { stories: [] };\n',
            })
            .graph({ createNodes });

        expect(Object.fromEntries(Object.values(graph.nodes).map(({ data: { root, targets = {} } }) => [root, 'build--storybook' in targets]))).toStrictEqual({ 'apps/listed': true, 'tools/marked': true });
    });
});
