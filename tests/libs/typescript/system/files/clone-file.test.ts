import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { cloneFile } from '@rasm/files/clone-file';
import { Array, DateTime, Effect, FileSystem } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const ENTRIES = ['file', 'link'] as const;
const paths = FileSystem.FileSystem.use((fs) => Effect.map(fs.makeTempDirectoryScoped(), (folder) => ({ fs, source: join(folder, 'source'), target: join(folder, 'target') })));
const linkedFile = (file: string) => {
    const link = `${file}.link`;
    return FileSystem.FileSystem.use((fs) => fs.writeFileString(file, file, { mode: 0o700 }).pipe(Effect.andThen(fs.symlink(file, link)), Effect.as({ file, link })));
};

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('cloneFile', (suite) => {
    suite.effect(
        'prunes a subtree by destination and preserves relative links on merge',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            const content = join(source, 'content');
            const link = join(target, 'link');
            const options = { recursive: true, filter: (_: string, destination: string) => Promise.resolve(destination !== join(target, 'private')) };
            yield* fs.makeDirectory(join(source, 'private'), { recursive: true });
            yield* fs.writeFileString(join(source, 'private', 'data'), target);
            yield* fs.writeFileString(content, source);
            yield* fs.symlink('content', join(source, 'link'));
            yield* fs.makeDirectory(target);
            yield* fs.symlink('previous', link);
            yield* cloneFile(source, target, { ...options, force: false });
            assert.sameMembers(yield* fs.readDirectory(target), ['content', 'link']);
            assert.strictEqual(yield* fs.readLink(link), 'previous');
            yield* cloneFile(source, target, options);
            yield* fs.writeFileString(content, target);
            assert.sameMembers(yield* fs.readDirectory(target), ['content', 'link']);
            assert.strictEqual(yield* fs.readLink(link), 'content');
            assert.strictEqual(yield* fs.readFileString(link), source);
        }),
    );

    suite.effect(
        'copies the referent with its mode and time and leaves a dangling destination alone',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            const { link } = yield* linkedFile(source);
            const copy = join(target, 'copy');
            const modified = yield* DateTime.nowAsDate;
            yield* fs.utimes(source, modified, modified);
            yield* cloneFile(link, copy, { dereference: true, preserveTimestamps: true });
            const { mode, mtime } = yield* fs.stat(copy);
            assertSome(mtime, modified);
            assert.strictEqual(mode, (yield* fs.stat(source)).mode);
            yield* fs.remove(source);
            yield* cloneFile(copy, link, { dereference: true, force: false });
            assert.isFalse(yield* fs.exists(source));
            assert.strictEqual(yield* fs.readLink(link), source);
            assert.strictEqual(yield* fs.readFileString(copy), source);
        }),
    );

    suite.effect.each(Array.cartesianWith(ENTRIES, ENTRIES, (from, to) => ({ from, to })))(
        'replaces a $to with a $from only when overwriting is enabled',
        Effect.fnUntraced(function* ({ from, to }) {
            const { fs, source, target } = yield* paths;
            const input = (yield* linkedFile(source))[from];
            const output = (yield* linkedFile(target))[to];
            const read = { file: fs.readFileString, link: fs.readLink };
            yield* cloneFile(input, output, { force: false });
            assert.strictEqual(yield* read[to](output), target);
            assert.strictEqual((yield* Effect.flip(cloneFile(input, output, { force: false, errorOnExist: true }))).reason._tag, 'AlreadyExists');
            assert.strictEqual(yield* read[to](output), target);
            yield* cloneFile(input, output, { recursive: undefined, preserveTimestamps: undefined, errorOnExist: undefined });
            assert.strictEqual(yield* read[from](output), source);
            assert.strictEqual(yield* read[from](input), source);
            assert.strictEqual(yield* fs.readFileString(target), to === 'link' ? target : source);
        }),
    );

    suite.effect(
        'rejects replacing an intermediate link without rejecting independent links to the same file',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            const { link } = yield* linkedFile(source);
            const first = `${link}.first`;
            yield* fs.symlink('source.link', target);
            yield* fs.symlink('target', first);
            assert.strictEqual((yield* Effect.flip(cloneFile(first, link))).reason._tag, 'BadResource');
            assert.strictEqual(yield* fs.readFileString(first), source);

            const other = `${link}.other`;
            yield* fs.symlink(source, other);
            yield* cloneFile(first, other);
            assert.strictEqual(yield* fs.readLink(other), 'target');
            assert.strictEqual(yield* fs.readFileString(other), source);
        }),
    );

    suite.effect(
        'preserves the source when its link traverses a directory alias and its parent',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            const actual = join(target, 'file');
            yield* fs.makeDirectory(join(target, 'sub'), { recursive: true });
            yield* fs.writeFileString(actual, source);
            yield* fs.symlink('target/sub', `${source}.alias`);
            yield* fs.symlink('source.alias/../file', source);
            assert.strictEqual((yield* Effect.flip(cloneFile(source, actual))).reason._tag, 'BadResource');
            assert.strictEqual(yield* fs.readFileString(source), source);
        }),
    );

    suite.effect(
        'rejects copying a directory without recursion or into its own subtree',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            yield* fs.makeDirectory(source);
            assert.strictEqual((yield* Effect.flip(cloneFile(source, target))).reason._tag, 'BadResource');
            assert.isFalse(yield* fs.exists(target));
            assert.strictEqual((yield* Effect.flip(cloneFile(source, join(source, 'copy'), { recursive: true }))).reason._tag, 'BadResource');
            assert.isEmpty(yield* fs.readDirectory(source));
        }),
    );
});
