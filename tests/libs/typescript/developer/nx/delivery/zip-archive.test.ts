import { join } from 'node:path';
import { ZipArchive } from '@rasm/nx/delivery/zip-archive';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

it('reads zip archive members directly and fails on missing members', async ({ workspace }) => {
    await workspace.zip('bundle.zip', { 'nested/info.txt': 'hello-zip' });
    const archive = join(workspace.root, 'bundle.zip');

    const content = await Runtime(ZipArchive.read(archive, 'nested/info.txt'));

    expect(new TextDecoder().decode(content)).toBe('hello-zip');
    await expect(Runtime(ZipArchive.read(archive, 'missing.txt'))).rejects.toThrow(/missing\.txt/v);
});
