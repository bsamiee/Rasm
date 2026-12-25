import { layer } from '@effect/platform-node/NodeFileSystem';
import { assert, it } from '@effect/vitest';
import { openFile } from '@rasm/pdf/open-file.node';
import { Effect, FileSystem, Struct } from 'effect';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'opens a file by its path, writes its bytes again, and tells a path leading to none from one the system refuses and from a folder',
    Effect.fnUntraced(function* () {
        const fs = yield* FileSystem.FileSystem;
        const file = yield* fs.makeTempFileScoped();
        const folder = yield* fs.makeTempDirectoryScoped();
        const bytes = yield* (yield* samplePdf({}, {})).save();
        yield* fs.writeFile(file, bytes);
        const document = yield* openFile(file);
        const refusals = yield* Effect.forEach([`${file}.absent`, `${file}/child`, `${file}${'x'.repeat(300)}`, folder], (path) => Effect.flip(openFile(path)));
        assert.deepStrictEqual([document.indices.length, yield* document.bytes, refusals.map(Struct.get('reason'))], [2, bytes, [{ _tag: 'Missing' }, { _tag: 'Missing' }, { _tag: 'Unavailable' }, { _tag: 'Unavailable' }]]);
    }, Effect.provide(layer)),
);
