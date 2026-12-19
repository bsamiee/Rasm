import { assert, describe, it } from '@effect/vitest';
import { MasterFile } from '@rasm/iconography/source/master-file';
import { Option, Result, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(MasterFile, () => {
    it.each([
        { name: 'home.svg', stem: 'home', size: Option.none() },
        { name: 'home-16.svg', stem: 'home', size: Option.some(16) },
        { name: 'arrow-left-24.svg', stem: 'arrow-left', size: Option.some(24) },
        { name: 'home-0.svg', stem: 'home-0', size: Option.none() },
    ])('reads $name as a drawing of $stem', ({ name, stem, size }) => {
        assert.deepStrictEqual(Schema.decodeUnknownSync(MasterFile.Name)(name), MasterFile.make({ stem, size }));
    });

    it.prop('appends a positive size before the SVG extension and recovers the stem', { file: MasterFile }, ({ file }) => {
        const { stem, size } = file;
        const name = Option.match(size, { onNone: () => `${stem}.svg`, onSome: (width) => `${stem}-${width}.svg` });
        assert.strictEqual(Schema.encodeSync(MasterFile.Name)(file), name);
        assert.deepStrictEqual(Schema.decodeUnknownSync(MasterFile.Name)(name), file);
    });

    it.each(['home.png', '', '.svg', '-16.svg'])('refuses %j, which names no SVG master', (name) => {
        assert.isTrue(Result.isFailure(Schema.decodeUnknownResult(MasterFile.Name)(name)));
    });
});
