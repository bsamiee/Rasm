import { existsSync } from 'node:fs';
import { join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { deploy } from '@rasm/nx-chrome/executors/deploy/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

// --- [TESTS] ---------------------------------------------------------------------------

it('names the store.json of an extension that leaves out a field the dashboard requires, changing nothing', async ({ workspace }) => {
    const item = { itemId: 'jpignaibiiemhngfjkcpokkamffknabf', category: 'Tools', description: 'Copies the tab link', purpose: 'Copy the tab link', justifications: {}, dataUsage: [] };
    const manifest = Formatter.formatJson({ manifest_version: 3, name: 'Clipper', version: '1.2.3', icons: { 128: 'icon.png' } });
    const shown = { listing: { 'Description*': item.description, Category: item.category, 'Homepage URL': '', 'Support URL': '' }, privacy: { 'Single purpose description*': item.purpose, 'Privacy policy URL*': '', 'tabs justification*': '' } };
    const pages = Record.mapEntries(shown, (fields, tab) => [`pages/${tab}.json`, Formatter.formatJson({ snapshot: { id: tab, role: 'RootWebArea', children: Record.collect<string, string, object>(fields, (name, value) => ({ id: name, role: 'textbox', name, value, required: name.endsWith('*') })) } })]);
    const at = (file: string) => join(workspace.root, 'pages', file);
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response('policy'));
    await workspace
        .install(import.meta.resolve('@rasm/nx-chrome/package.json'))
        .write({ '.gitignore': '*.zip\nnode_modules\n', ...pages, 'clipper/manifest.json': manifest, 'clipper/store.json': Formatter.formatJson(item) })
        .commands({
            gh: 'echo https://github.com/acme/clipper/blob/main/clipper/PRIVACY.md',
            'chrome-devtools': `case "$1" in\n    status) echo --auto-connect ;;\n    new_page) echo '{"pages":[{"id":1,"url":"https://chrome.google.com/webstore/devconsole/publisher-7","selected":true}]}' ;;\n    navigate_page) echo "\${4##*/}" > '${at('tab')}'; echo '{}' ;;\n    take_snapshot) cat '${at('.')}'/"$(cat '${at('tab')}').json" ;;\n    close_page) echo '{}' ;;\n    *) echo "$*" >> '${at('changed')}'; echo '{}' ;;\nesac`,
        })
        .zip('clipper/clipper.zip', { 'manifest.json': manifest, 'icon.png': '' });
    const graph = await workspace.graph(chrome);

    await expect(workspace.execute(deploy, { graph, project: 'clipper', target: 'deploy' })).rejects.toSatisfy(matchError(/clipper\/store\.json: refused \(requires tabs justification\*, which nothing states\)/v));
    expect(existsSync(at('changed'))).toBe(false);
});
