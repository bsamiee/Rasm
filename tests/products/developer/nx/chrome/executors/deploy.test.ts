import { existsSync } from 'node:fs';
import { join } from 'node:path';
import chrome from '@rasm/nx-chrome';
import { deployExecutor } from '@rasm/nx-chrome/executors/deploy/executor';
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
    const dashboardFields = { listing: { 'Description*': item.description, Category: item.category, 'Homepage URL': '', 'Support URL': '' }, privacy: { 'Single purpose description*': item.purpose, 'Privacy policy URL*': '', 'tabs justification*': '' } };
    const pages = Record.mapEntries(dashboardFields, (fields, tab) => [`pages/${tab}.json`, Formatter.formatJson({ snapshot: { id: tab, role: 'RootWebArea', children: Record.collect<string, string, object>(fields, (name, value) => ({ id: name, role: 'textbox', name, value, required: name.endsWith('*') })) } })]);
    const pageFile = (file: string) => join(workspace.root, 'pages', file);
    vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response('policy'));
    await workspace
        .install(import.meta.resolve('@rasm/nx-chrome/package.json'))
        .write({ '.gitignore': '*.zip\nnode_modules\n', ...pages, 'clipper/manifest.json': manifest, 'clipper/store.json': Formatter.formatJson(item) })
        .commands({
            gh: 'echo https://github.com/acme/clipper/blob/main/clipper/PRIVACY.md',
            'chrome-devtools': `case "$1" in\n    status) echo --auto-connect ;;\n    new_page) echo '{"pages":[{"id":1,"url":"https://chrome.google.com/webstore/devconsole/publisher-7","selected":true}]}' ;;\n    navigate_page) echo "\${4##*/}" > '${pageFile('tab')}'; echo '{}' ;;\n    take_snapshot) cat '${pageFile('.')}'/"$(cat '${pageFile('tab')}').json" ;;\n    close_page) echo '{}' ;;\n    *) echo "$*" >> '${pageFile('changed')}'; echo '{}' ;;\nesac`,
        })
        .zip('clipper/clipper.zip', { 'manifest.json': manifest, 'icon.png': '' });
    const graph = await workspace.graph(chrome);

    await expect(workspace.execute(deployExecutor, { graph, project: 'clipper', target: 'deploy' })).rejects.toSatisfy(matchError(/clipper\/store\.json: refused \(requires tabs justification\*, which nothing states\)/v));
    expect(existsSync(pageFile('changed'))).toBe(false);
});
