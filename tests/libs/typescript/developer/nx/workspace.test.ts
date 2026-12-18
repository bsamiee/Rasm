import { NxWorkspace } from '@rasm/nx/workspace';
import { expect, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('checks workspace path containment', () => {
    expect(['', 'a/b', '..foo', '..', '../a', '/abs'].map(NxWorkspace.isContained)).toStrictEqual([true, true, true, false, false, false]);
});

it('lists normalized ancestor directories across POSIX and Windows separators', () => {
    expect([NxWorkspace.ancestors('a/b/c'), NxWorkspace.ancestors('a\\b\\c\\')]).toStrictEqual([
        ['a/b', 'a', '.'],
        ['a/b', 'a', '.'],
    ]);
});
