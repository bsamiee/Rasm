import { execFileSync } from 'node:child_process';
import { chmodSync, copyFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { CodeDiff } from '@rasm/web-ui/code/diff';
import { Effect, Number, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const editedLines: Readonly<Record<number, string>> = { 3: 'LINE 3', 30: '++ 30' };

const createLines = (count: number, line = (index: number) => `line ${index}`) => `${Array.from({ length: count }, (_, index) => line(index + 1)).join('\n')}\n`;

const changedFolder = Effect.map(temporaryFolder({ 'long.ts': createLines(40), 'a b/c d.ts': 'one\n', 'سلام.md': 'x\n', 'old.ts': createLines(20), 'gone.ts': 'a\n-- b\n', 'picture.bin': Uint8Array.of(0, 1, 2), 'b/tab\tand "quote".ts': 'a\n', 'run.sh': 'a\n', 'kept.ts': createLines(30) }), (folder) => {
    const git = (...args: readonly string[]) => execFileSync('git', ['-c', 'user.name=a', '-c', 'user.email=a@example.com', '-c', 'commit.gpgsign=false', '-c', 'core.hooksPath=/dev/null', ...args], { cwd: folder, encoding: 'utf-8' });
    const write = (name: string, content: string | Uint8Array) => writeFileSync(join(folder, name), content);
    git('init', '-q');
    git('add', '-A');
    git('commit', '-qm', 'a');
    write('long.ts', `${createLines(40, (index) => editedLines[index] ?? `line ${index}`)}end`);
    write('a b/c d.ts', 'one\ntwo\n');
    write('سلام.md', 'y\n');
    renameSync(join(folder, 'old.ts'), join(folder, 'new.ts'));
    rmSync(join(folder, 'gone.ts'));
    write('fresh.ts', 'n\n');
    write('empty.ts', '');
    write('picture.bin', Uint8Array.of(0, 9));
    write('b/tab\tand "quote".ts', 'b\n');
    chmodSync(join(folder, 'run.sh'), 0o755);
    copyFileSync(join(folder, 'kept.ts'), join(folder, 'copy.ts'));
    write('kept.ts', `${createLines(30)}z\n`);
    git('add', '-A');
    return git;
});

const summary = (patch: string) => CodeDiff.parsePatch(patch).map(({ before, after, status, isBinary, additions, deletions }) => ({ before, after, status, isBinary, additions, deletions }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('a Git patch', () => {
    it.effect.each([
        { form: [], name: 'with the prefixes of this machine' },
        { form: ['--no-prefix'], name: 'without prefixes' },
        { form: ['--src-prefix=a/', '--dst-prefix=b/'], name: 'with a/ and b/' },
        { form: ['--src-prefix=i/', '--dst-prefix=w/'], name: 'with i/ and w/' },
    ])(
        'names each file and counts its lines as Git does, $name',
        Effect.fnUntraced(
            function* ({ form }) {
                const git = yield* changedFolder;
                const lineCounts = git('diff', '--cached', '-M', '-C', '--numstat', '-z').split('\0').slice(0, -1);
                const files = summary(git('diff', '--cached', '-M', '-C', ...form));
                const total = (side: 'inserted' | 'deleted') => Number.sumAll(lineCounts.map((row) => globalThis.Number(/^(?<inserted>\d+)\t(?<deleted>\d+)\t/v.exec(row)?.groups?.[side] ?? 0)));

                assert.sameDeepMembers(
                    files.map(({ before, after, status }) => [status, before, after]),
                    [
                        ['added', undefined, 'empty.ts'],
                        ['added', undefined, 'fresh.ts'],
                        ['changed', 'a b/c d.ts', 'a b/c d.ts'],
                        ['changed', 'b/tab\tand "quote".ts', 'b/tab\tand "quote".ts'],
                        ['changed', 'kept.ts', 'kept.ts'],
                        ['changed', 'long.ts', 'long.ts'],
                        ['changed', 'picture.bin', 'picture.bin'],
                        ['changed', 'run.sh', 'run.sh'],
                        ['changed', 'سلام.md', 'سلام.md'],
                        ['copied', 'kept.ts', 'copy.ts'],
                        ['deleted', 'gone.ts', undefined],
                        ['renamed', 'old.ts', 'new.ts'],
                    ],
                );
                assert.deepStrictEqual([Number.sumAll(files.map(({ additions }) => additions)), Number.sumAll(files.map(({ deletions }) => deletions))], [total('inserted'), total('deleted')]);
                assert.deepStrictEqual(
                    files.filter(({ isBinary }) => isBinary).map(({ after }) => after),
                    ['picture.bin'],
                );
            },
            Effect.scoped,
            Effect.provide(layer),
        ),
    );

    it.effect.prop(
        'reads every line that has arrived of a patch that is still arriving',
        { fraction: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })) },
        Effect.fnUntraced(
            function* ({ fraction }) {
                const git = yield* changedFolder;
                const patch = git('diff', '--cached', '-M', '-C');
                const partialPatch = CodeDiff.parsePatch(patch.slice(0, Math.floor(fraction * patch.length)).replace(/\n[^\n]*$/v, '\n'));
                const completePatch = CodeDiff.parsePatch(patch);

                partialPatch.forEach(({ hunks }, file) => hunks.forEach(({ rows }, hunk) => assert.deepStrictEqual(rows, completePatch[file]?.hunks[hunk]?.rows.slice(0, rows.length))));
            },
            Effect.scoped,
            Effect.provide(layer),
        ),
        { arbitrary: { runs: 20 } },
    );
});
