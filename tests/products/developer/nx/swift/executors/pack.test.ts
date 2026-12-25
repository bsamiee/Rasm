import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { packExecutor } from '@rasm/nx-swift/executors/pack/executor';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { expect } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

test('leaves the archives of its own run in a folder, without the one of an app under its earlier name, and every other file', async ({ workspace }) => {
    workspace.write({ 'out/Viewer.zip': 'earlier', 'out/notes.txt': 'notes', 'out/Viewer.dmg': 'released' }).commands({ plutil: 'for last; do :; done; echo "Applications/$(basename "$(dirname "$last")" .xcarchive).app"', ditto: 'for last; do :; done; echo archive > "$last"' });

    const { success } = await packExecutor({ archives: ['Reader', 'Writer'].map((name) => ({ path: `${name}.xcarchive`, outputPath: 'out' })) }, workspace.context({ graph: { nodes: { Reader: { name: 'Reader', type: 'app', data: { root: '.' } } }, dependencies: {} }, project: 'Reader', target: 'pack' }));

    expect({ success, files: readdirSync(join(workspace.root, 'out')).toSorted() }).toStrictEqual({ success: true, files: ['Reader.zip', 'Viewer.dmg', 'Writer.zip', 'notes.txt'] });
});
