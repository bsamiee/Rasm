import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { cloneFile } from '@rasm/files/clone-file';
import { DateTime, Effect, FileSystem } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const paths = FileSystem.FileSystem.use((fs) => Effect.map(fs.makeTempDirectoryScoped(), (folder) => ({ fs, source: join(folder, 'source'), target: join(folder, 'target') })));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('cloneFile', (suite) => {
    suite.effect(
        'filters a subtree by destination and keeps relative links inside the copy',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            yield* fs.makeDirectory(join(source, 'private'), { recursive: true });
            yield* fs.writeFileString(join(source, 'private', 'data'), target);
            yield* fs.writeFileString(join(source, 'content'), source);
            yield* fs.symlink('content', join(source, 'link'));
            yield* cloneFile(source, target, { recursive: true, filter: (_, destination) => Promise.resolve(destination !== join(target, 'private')) });
            yield* fs.writeFileString(join(source, 'content'), target);
            assert.sameMembers(yield* fs.readDirectory(target), ['content', 'link']);
            assert.strictEqual(yield* fs.readLink(join(target, 'link')), 'content');
            assert.strictEqual(yield* fs.readFileString(join(target, 'link')), source);
        }),
    );

    suite.effect(
        'copies a link target and its modification time into a new directory',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            const link = `${source}.link`;
            const copy = join(target, 'copy');
            const modified = yield* DateTime.nowAsDate;
            yield* fs.writeFileString(source, source);
            yield* fs.utimes(source, modified, modified);
            yield* fs.symlink(source, link);
            yield* cloneFile(link, copy, { dereference: true, preserveTimestamps: true });
            assertSome((yield* fs.stat(copy)).mtime, modified);
            yield* fs.remove(source);
            assert.strictEqual(yield* fs.readFileString(copy), source);
        }),
    );

    suite.effect(
        'leaves the destination intact on conflict and overwrites it by default',
        Effect.fnUntraced(function* () {
            const { fs, source, target } = yield* paths;
            yield* fs.writeFileString(source, source);
            yield* fs.writeFileString(target, target);
            yield* cloneFile(source, target, { force: false });
            assert.strictEqual(yield* fs.readFileString(target), target);
            const failure = yield* Effect.flip(cloneFile(source, target, { force: false, errorOnExist: true }));
            assert.strictEqual(failure.reason._tag, 'AlreadyExists');
            assert.strictEqual(yield* fs.readFileString(target), target);
            yield* cloneFile(source, target);
            assert.strictEqual(yield* fs.readFileString(target), source);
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
