import { hash } from 'node:crypto';
import { assert } from '@effect/vitest';
import { transfer } from '@rasm/ssh/transfer';
import { Array, Effect, FileSystem, Option, Order, Path, PathFilter, Record, Ref, Result } from 'effect';
import { Sshd } from '#/sshd';

// --- [FIXTURES] ------------------------------------------------------------------------

const texts = { top: new TextEncoder().encode('top file\n'.repeat(4096)), nested: new TextEncoder().encode('nested file\n'.repeat(4096)) };
const digest = (bytes: Uint8Array) => hash('sha256', bytes);

const places = Effect.gen(function* () {
    const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
    const [{ connection, run }, folder, local] = yield* Effect.all([sshd.client('transfer'), sshd.scratch, fs.makeTempDirectoryScoped()]);
    return { fs, path, run, folder, local, sftp: yield* connection.sftp };
});

// --- [TESTS] ---------------------------------------------------------------------------

Sshd.describe('transfer', (it) => {
    it.effect(
        'moves a tree to a remote host and back, keeping a symbolic link as a link, a read-only folder read-only, and file times',
        Effect.fnUntraced(function* () {
            const { fs, path, folder, local, sftp } = yield* places;
            const source = path.join(local, 'source');
            const copied = path.join(local, 'copied');
            yield* fs.makeDirectory(path.join(source, 'locked'), { recursive: true });
            yield* Effect.all([fs.writeFileString(path.join(source, 'root.txt'), 'root'), fs.writeFileString(path.join(source, 'locked', 'child.txt'), 'child'), fs.symlink('root.txt', path.join(source, 'link.txt'))]);
            yield* fs.utimes(path.join(source, 'root.txt'), 1_700_000_000, 1_700_000_000);
            const lock = (folderPath: string) => Effect.acquireRelease(fs.chmod(folderPath, 0o555), () => Effect.ignore(fs.chmod(folderPath, 0o755)));
            yield* lock(path.join(source, 'locked'));
            const options = { followSymlinks: false, preserveTimestamps: true };
            yield* Effect.acquireRelease(transfer({ fs, path: source }, { fs: sftp, path: `${folder}/tree` }, options), () => Effect.ignore(sftp.chmod(`${folder}/tree/locked`, 0o755)));
            yield* transfer({ fs: sftp, path: `${folder}/tree` }, { fs, path: copied }, options);
            yield* lock(path.join(copied, 'locked'));
            assert.deepStrictEqual(
                yield* Effect.all([
                    sftp.readLink(`${folder}/tree/link.txt`),
                    Effect.map(sftp.stat(`${folder}/tree/locked`), ({ mode }) => mode & 0o777),
                    fs.readLink(path.join(copied, 'link.txt')),
                    fs.readFileString(path.join(copied, 'locked', 'child.txt')),
                    Effect.map(fs.stat(path.join(copied, 'locked')), ({ mode }) => mode & 0o777),
                    Effect.map(fs.stat(path.join(copied, 'root.txt')), ({ mtime }) => Option.map(mtime, (modifiedAt) => modifiedAt.getTime())),
                ]),
                ['root.txt', 0o555, 'root.txt', 'child', 0o555, Option.some(1_700_000_000_000)],
            );
        }),
    );

    it.effect(
        'fails a copy within a file system whose every path is gone, in place of asking for a parent for ever',
        Effect.fnUntraced(function* () {
            const { fs, path, local } = yield* places;
            const gone = { ...fs, realPath: () => fs.realPath(path.join(local, 'absent')) };
            assert.strictEqual((yield* Effect.flip(transfer({ fs: gone, path: local }, { fs: gone, path: path.join(local, 'inside') }))).reason._tag, 'NotFound');
        }),
    );

    it.effect(
        'refuses a folder holding a symbolic link back to itself when following links',
        Effect.fnUntraced(function* () {
            const { fs, path, folder, local, sftp } = yield* places;
            yield* fs.symlink(local, path.join(local, 'loop'));
            assert.strictEqual((yield* Effect.flip(transfer({ fs, path: local }, { fs: sftp, path: `${folder}/cycle` }))).reason._tag, 'BadArgument');
        }),
    );

    it.effect(
        'moves a folder following symbolic links to their target files and folders, replacing a file that stands there',
        Effect.fnUntraced(function* () {
            const { fs, path, folder, local, sftp, run } = yield* places;
            yield* fs.makeDirectory(path.join(local, 'subdir'));
            yield* Effect.all([fs.writeFile(path.join(local, 'copy'), texts.top), fs.writeFile(path.join(local, 'subdir', 'copy'), texts.nested)]);
            yield* Effect.all([fs.symlink(path.join(local, 'copy'), path.join(local, 'copy-sym')), fs.symlink(path.join(local, 'subdir'), path.join(local, 'subdir-sym'))]);
            yield* Effect.andThen(sftp.makeDirectory(`${folder}/up`), sftp.writeFile(`${folder}/up/copy`, new Uint8Array(texts.top.length * 2)));
            yield* transfer({ fs, path: local }, { fs: sftp, path: `${folder}/up` });
            const listed = yield* run(['sh', '-c', `cd ${folder}/up && find . -type f | sort | xargs sha256sum`]);
            assert.deepStrictEqual(listed.trim().split('\n'), [`${digest(texts.top)}  ./copy`, `${digest(texts.top)}  ./copy-sym`, `${digest(texts.nested)}  ./subdir-sym/copy`, `${digest(texts.nested)}  ./subdir/copy`]);
        }),
    );

    it.effect(
        'moves the entries its filter keeps, leaving out a refused folder with all in it, and reports each file it wrote',
        Effect.fnUntraced(function* () {
            const { fs, path, folder, local, sftp } = yield* places;
            yield* Effect.all([fs.makeDirectory(path.join(local, 'out', 'cache'), { recursive: true }), fs.makeDirectory(path.join(local, 'cache'))]);
            const files = { 'app.js': 'app', 'app.js.map': 'map', 'cache/kept.js': 'cached', 'out/page.js': 'page', 'out/cache/deep.js': 'deep' };
            yield* Effect.forEach(Record.toEntries(files), ([file, text]) => fs.writeFileString(path.join(local, file), text));
            const written = yield* Ref.make<readonly (readonly [string, bigint])[]>([]);
            const ignored = [PathFilter.exclude('*.map'), PathFilter.exclude('cache')];
            yield* transfer({ fs, path: local }, { fs: sftp, path: `${folder}/kept` }, { filter: ignored, onFile: (entry, { size }) => Ref.update(written, Array.append([entry, size] as const)) });
            const listed = yield* sftp.list(`${folder}/kept`);
            assert.deepStrictEqual(
                [
                    Array.sort(yield* sftp.readDirectory(`${folder}/kept`, { recursive: true }), Order.String),
                    Array.sortWith(yield* Ref.get(written), ([entry]) => entry, Order.String),
                    Array.sort(
                        listed.map(({ name, longname, info }) => `${info.type} ${longname.startsWith('d')} ${longname.endsWith(` ${name}`)} ${name}`),
                        Order.String,
                    ),
                ],
                [
                    ['app.js', 'out', 'out/cache', 'out/cache/deep.js', 'out/page.js'],
                    [
                        ['app.js', 3n],
                        ['out/cache/deep.js', 4n],
                        ['out/page.js', 4n],
                    ],
                    ['Directory true true out', 'File false true app.js'],
                ],
            );
        }),
    );

    it.effect(
        'uploads the files a pattern selects at any depth with the folders holding them alone, and downloads what an inherited exclusion includes again',
        Effect.fnUntraced(function* () {
            const [sshd, fs, path] = yield* Effect.all([Sshd, FileSystem.FileSystem, Path.Path]);
            const [{ connection, run }, folder, local] = yield* Effect.all([sshd.client('members'), sshd.scratch, fs.makeTempDirectoryScoped()]);
            const files = ['app.js', 'notes.md', 'docs/guide.md', 'lib/deep/page.js', 'lib/deep/page.md'];
            yield* Effect.forEach(files, (file) => Effect.andThen(fs.makeDirectory(path.join(local, 'site', path.dirname(file)), { recursive: true }), fs.writeFileString(path.join(local, 'site', file), file)));
            yield* fs.symlink('/run/none', path.join(local, 'site', 'dangling.md'));
            yield* connection.upload(path.join(local, 'site'), `${folder}/site`, { filter: ['**/*.js', '!dangling.md'] });
            yield* run(['sh', '-c', `cd ${folder}/site && mkdir logs empty && echo one > logs/keep.log && echo two > logs/debug.log`]);
            yield* connection.download(`${folder}/site`, path.join(local, 'back'), { filter: PathFilter.make([PathFilter.exclude('logs', { subtree: 'inherit' }), PathFilter.include('logs/keep.log')]) });
            const listed = yield* run(['sh', '-c', `cd ${folder}/site && find . -mindepth 1 -not -path './logs*' -not -name empty | sort`]);
            assert.deepStrictEqual(
                [listed.trim().split('\n'), Array.sort(yield* fs.readDirectory(path.join(local, 'back'), { recursive: true }), Order.String)],
                [
                    ['./app.js', './lib', './lib/deep', './lib/deep/page.js'],
                    ['app.js', 'empty', 'lib', 'lib/deep', 'lib/deep/page.js', 'logs', 'logs/keep.log'],
                ],
            );
        }),
    );

    it.effect.each([
        { copied: 'a file', standing: 'a file, by a copy that states no overwrite', stand: 'echo standing > target', act: ({ copy }: FileSystem.FileSystem, folder: string) => copy(`${folder}/file`, `${folder}/target`), left: ['target: standing'] },
        { copied: 'a file', standing: 'a file, by a copy whose overwrite is undefined', stand: 'echo standing > target', act: ({ copy }: FileSystem.FileSystem, folder: string) => copy(`${folder}/file`, `${folder}/target`, { overwrite: undefined }), left: ['target: standing'] },
        { copied: 'a file', standing: 'a file, by a copy told to overwrite', stand: 'echo standing > target', act: ({ copy }: FileSystem.FileSystem, folder: string) => copy(`${folder}/file`, `${folder}/target`, { overwrite: true }), left: ['target: copied'] },
        { copied: 'a file', standing: 'a file, where it is told to refuse', stand: 'echo standing > target', act: (fs: FileSystem.FileSystem, folder: string) => transfer({ fs, path: `${folder}/file` }, { fs, path: `${folder}/target` }, { existing: 'refuse' }), refused: 'AlreadyExists', left: ['target: standing'] },
        {
            copied: 'a folder',
            standing: 'a folder holding one of its files, by a copy that states no overwrite',
            stand: 'mkdir target; echo standing > target/new; echo copied > tree/more',
            act: ({ copy }: FileSystem.FileSystem, folder: string) => copy(`${folder}/tree`, `${folder}/target`),
            left: ['target/more: copied', 'target/new: standing'],
        },
        { copied: 'a file', standing: 'a link to a file', stand: 'echo standing > other; ln -s other target', act: (fs: FileSystem.FileSystem, folder: string) => transfer({ fs, path: `${folder}/file` }, { fs, path: `${folder}/target` }), left: ['other: standing', 'target: copied'] },
        {
            copied: 'a folder',
            standing: 'a link to a folder',
            stand: 'mkdir release; echo standing > release/old; ln -s release target',
            act: (fs: FileSystem.FileSystem, folder: string) => transfer({ fs, path: `${folder}/tree` }, { fs, path: `${folder}/target` }),
            left: ['release/new: copied', 'release/old: standing', 'target -> release', 'target/new: copied', 'target/old: standing'],
        },
        {
            copied: 'a pipe',
            standing: 'a link to a file',
            stand: 'mkfifo pipe; echo standing > other; ln -s other target',
            act: (fs: FileSystem.FileSystem, folder: string) => transfer({ fs, path: `${folder}/pipe` }, { fs, path: `${folder}/target` }),
            refused: 'BadArgument',
            left: ['other: standing', 'target -> other'],
        },
        { copied: 'a link', standing: 'a link to a folder', stand: 'mkdir release; ln -s release target', act: (fs: FileSystem.FileSystem, folder: string) => transfer({ fs, path: `${folder}/link` }, { fs, path: `${folder}/target` }, { followSymlinks: false }), left: ['target -> tree', 'target/new: copied'] },
    ] as const)(
        'puts $copied where $standing stands, touching nothing it was not asked to',
        Effect.fnUntraced(function* ({ stand, act, left, ...expected }) {
            const { sftp, folder, run } = yield* places;
            yield* run(['sh', '-c', `cd ${folder} && mkdir tree && echo copied | tee file > tree/new && ln -s tree link && ${stand}`]);
            const refused = yield* Effect.map(Effect.result(act(sftp, folder)), Result.getFailure);
            const listed = yield* run(['sh', '-c', `cd ${folder} && for at in other release/* target target/*; do if [ -L $at ]; then echo "$at -> $(readlink $at)"; elif [ -f $at ]; then echo "$at: $(cat $at)"; fi; done`]);
            assert.deepStrictEqual([Option.map(refused, ({ reason }) => reason._tag), listed.trim().split('\n')], [Option.fromUndefinedOr('refused' in expected ? expected.refused : undefined), left]);
        }),
    );
});
