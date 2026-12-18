import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { MasterFile } from '@rasm/iconography/source/master-file';
import { Effect, Option, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(MasterFile, () => {
    it.effect.each([
        { name: 'home.svg', stem: 'home', size: Option.none() },
        { name: 'home-16.svg', stem: 'home', size: Option.some(16) },
        { name: 'arrow-left-24.svg', stem: 'arrow-left', size: Option.some(24) },
        { name: 'home-0.svg', stem: 'home-0', size: Option.none() },
    ] as const)(
        'reads $name as a drawing of $stem',
        Effect.fnUntraced(function* ({ name, stem, size }) {
            assert.deepStrictEqual(yield* Schema.decodeEffect(MasterFile.Name)(name), MasterFile.make({ stem, size }));
        }),
    );

    it.effect.prop(
        'reads back every file it names',
        { file: MasterFile },
        Effect.fnUntraced(function* ({ file }) {
            const name = yield* Schema.encodeEffect(MasterFile.Name)(file);
            assert.deepStrictEqual(yield* Schema.decodeEffect(MasterFile.Name)(name), file);
        }),
    );

    it.effect.each(['home.png', '', '.svg', '-16.svg'])(
        'refuses %j, which names no glyph of an SVG',
        Effect.fnUntraced(function* (name) {
            assertInstanceOf(yield* Effect.flip(Schema.decodeUnknownEffect(MasterFile.Name)(name)), Schema.SchemaError);
        }),
    );
});
