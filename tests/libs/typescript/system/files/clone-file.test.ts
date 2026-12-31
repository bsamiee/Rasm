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
            const alias = `${source}.alias`;
            yield* fs.symlink(source, alias);
            yield* cloneFile(`${alias}/`, `${target}/`, options);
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
        'refuses to merge a directory through a destination link when dereferencing the source',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            const alias = `${target}.alias`;
            yield* fs.makeDirectory(source);
            yield* fs.writeFileString(join(source, 'file'), source);
            yield* fs.makeDirectory(target);
            yield* fs.symlink(target, alias);
            assert.strictEqual((yield* Effect.flip(cloneFile(source, alias, { recursive: true, dereference: true }))).reason._tag, 'BadResource');
            assert.strictEqual((yield* Effect.flip(cloneFile(source, `${alias}/`, { recursive: true, dereference: true }))).reason._tag, 'BadResource');
            assert.isEmpty(yield* fs.readDirectory(target));
            assert.strictEqual(yield* fs.readLink(alias), target);
        }),
    );

    suite.effect.each(ENTRIES)(
        'preserves the directory link a source %s traverses',
        Effect.fnUntraced(function* (kind) {
            const { fs, source, target } = yield* paths;
            const alias = `${target}.alias`;
            const input = { file: join(alias, 'file'), link: source };
            yield* fs.makeDirectory(target);
            yield* fs.writeFileString(join(target, 'file'), source);
            yield* fs.symlink('target', alias);
            yield* fs.symlink('target.alias', `${source}.parent`);
            yield* fs.symlink('source.parent/file', source);
            assert.strictEqual((yield* Effect.flip(cloneFile(input[kind], alias))).reason._tag, 'BadResource');
            assert.strictEqual(yield* fs.readLink(alias), 'target');
            assert.strictEqual(yield* fs.readFileString(input[kind]), source);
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
        'copies the tree reached through a directory link and its parent with the original filter paths',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            const alias = `${source}.alias`;
            const input = `${alias}/../tree`;
            const output = `${alias}/../copy/`;
            const decoy = join(source, '..', 'tree');
            yield* fs.makeDirectory(join(source, 'sub'), { recursive: true });
            yield* fs.symlink(join(source, 'sub'), alias);
            yield* fs.makeDirectory(join(source, 'tree'));
            yield* fs.writeFileString(join(source, 'tree', 'file'), source);
            yield* fs.makeDirectory(decoy);
            yield* fs.writeFileString(join(decoy, 'file'), target);
            yield* cloneFile(input, output, { recursive: true, filter: (path, dest) => (path === input && dest === output) || (path === `${input}/file` && dest === `${output}file`) });
            assert.strictEqual(yield* fs.readFileString(join(source, 'copy', 'file')), source);
            assert.isFalse(yield* fs.exists(join(source, '..', 'copy')));
        }),
    );

    suite.effect(
        'preserves a file addressed as a directory on either side of a copy',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            yield* fs.writeFileString(source, source);
            yield* fs.writeFileString(target, target);
            assert.strictEqual((yield* Effect.flip(cloneFile(source, `${target}/`))).reason._tag, 'BadResource');
            assert.strictEqual((yield* Effect.flip(cloneFile(`${source}/`, target))).reason._tag, 'BadResource');
            assert.strictEqual(yield* fs.readFileString(target), target);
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
            yield* fs.symlink(source, target);
            const nested = join(target, 'new', 'sub', 'copy');
            assert.strictEqual((yield* Effect.flip(cloneFile(source, nested, { recursive: true, filter: (path) => path === source }))).reason._tag, 'BadResource');
            assert.isEmpty(yield* fs.readDirectory(source));
        }),
    );
});
