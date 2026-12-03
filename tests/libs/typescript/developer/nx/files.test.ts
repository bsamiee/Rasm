import { globParent, globFiles, inside, isWorkspacePath } from '@rasm/nx/files';
import { it } from '@rasm/testing/nx';
import { Effect } from 'effect';
import { describe, expect } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(inside, () => {
    it.for([
        { folder: 'libs/core', file: 'libs/core', held: true, partition: 'the folder itself' },
        { folder: 'libs/core', file: 'libs/core/src/deep/main.ts', held: true, partition: 'a nested file' },
        { folder: 'libs/core', file: 'libs/coreutils/index.ts', held: false, partition: 'a sibling sharing the name as a prefix' },
        { folder: 'libs/core/src', file: 'libs/core', held: false, partition: 'the parent' },
        { folder: '.', file: 'apps/tool/main.ts', held: true, partition: 'a file under the root' },
        { folder: '.', file: '../sibling/file.ts', held: false, partition: 'a file climbing out of the root' },
        { folder: 'apps/tool', file: 'apps/tool/../core/main.ts', held: false, partition: 'a file climbing out through a dot-dot segment' },
        { folder: 'apps/tool', file: 'apps/tool/..cache/out.txt', held: true, partition: 'a name starting with two dots' },
        { folder: '/srv/workspace/apps', file: '/srv/workspace/apps/tool/main.ts', held: true, partition: 'an absolute file in an absolute folder' },
        { folder: '/srv/workspace/apps', file: '/srv/workspace/..apps/main.ts', held: false, partition: 'an absolute file in a two-dot sibling' },
    ])('reads $file inside $folder as $held, $partition', ({ folder, file, held }) => {
        expect(inside(folder)(file)).toBe(held);
    });
});

describe(isWorkspacePath, () => {
    it.for([
        { at: 'libs/core/index.ts', held: true, partition: 'a workspace file' },
        { at: '..cache/out.txt', held: true, partition: 'a file under a two-dot folder' },
        { at: 'libs/node_modules.cache/index.ts', held: true, partition: 'a folder sharing the node_modules name as a prefix' },
        { at: '../outside/tsconfig.json', held: false, partition: 'a file above the workspace' },
        { at: String.raw`..\outside\tsconfig.json`, held: false, partition: 'a file above the workspace in Windows separators' },
        { at: '/etc/hosts', held: false, partition: 'an absolute file' },
        { at: 'libs/core/node_modules/effect/package.json', held: false, partition: 'an installed file' },
        { at: String.raw`libs\core\node_modules\effect\package.json`, held: false, partition: 'an installed file in Windows separators' },
    ])('reads $at within the workspace as $held, $partition', ({ at, held }) => {
        expect(isWorkspacePath(at)).toBe(held);
    });
});

describe(globParent, () => {
    it.for([
        { glob: 'libs/core', base: 'libs/core', partition: 'a folder' },
        { glob: 'libs/core/**/*.js', base: 'libs/core', partition: 'a glob under a folder' },
        { glob: '.artifacts/lib?/types', base: '.artifacts', partition: 'a glob segment above a literal one' },
        { glob: 'libs/core/@(a|b).txt', base: 'libs/core', partition: 'an extglob' },
        { glob: '**/*', base: '.', partition: 'a glob from the root' },
        { glob: '../escaped', base: '../escaped', partition: 'a folder above the root' },
    ])('reads the literal folder of $glob as $base, $partition', ({ glob, base }) => {
        expect(globParent(glob)).toBe(base);
    });
});

describe(globFiles, () => {
    it('matches no file for no pattern and the files of a folder for its glob', async ({ workspace }) => {
        workspace.write({ 'libs/core/index.ts': '', 'libs/core/src/main.ts': '', 'apps/tool/main.ts': '' });

        const found = await Effect.runPromise(Effect.all([globFiles(workspace.root, []), globFiles(workspace.root, ['libs/core/**'])]));

        expect(found.map((files) => files.toSorted())).toStrictEqual([[], ['libs/core/index.ts', 'libs/core/src/main.ts']]);
    });
});
