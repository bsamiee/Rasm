import { assert, describe, it } from '@effect/vitest';
import { Lut } from '@rasm/color/image/lut';
import { Ocio } from '@rasm/color/image/ocio';
import { type RGBColorSpace, spaces } from 'colorjs.io/fn';
import { Function, Option, Record, Result, Schema, flow } from 'effect';
import { Yaml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

const Config = Schema.Struct({
    search_path: Schema.String,
    roles: Schema.Struct({ reference: Schema.String }),
    colorspaces: Schema.Array(Schema.Struct({ name: Schema.String, aliases: Schema.String.pipe(Schema.Array, Schema.optionalKey) })),
    looks: Schema.Array(Schema.Struct({ name: Schema.String, process_space: Schema.String, transform: Schema.Struct({ src: Schema.String }) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeConfig = flow((yaml: string) => Yaml.parse(yaml.replaceAll(/!<[0-9A-Za-z]+>/gv, '')), Result.flatMap(Schema.decodeUnknownResult(Config)));

// --- [FIXTURES] ------------------------------------------------------------------------

const identityOver = (space: RGBColorSpace) => Lut.of(Function.identity, { input: space, output: space, size: 2 });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Ocio, () => {
    it.each([
        { name: 'a space OpenColorIO expresses itself', space: spaces.sRGB_Linear, reference: 'aces2065-1', role: 'ACES2065-1', cubes: 1 },
        { name: 'a space it needs a cube to and from', space: spaces.sRGB, reference: 'xyz-d65', role: 'CIE-XYZ-D65', cubes: 3 },
    ] as const)('registers a look on $name over reference $reference', ({ space, reference, role, cubes }) => {
        const Neutral = Result.getOrThrow(identityOver(space));
        const { yaml, files } = Result.getOrThrow(Ocio.config({ looks: { Neutral }, reference }));
        const { search_path, roles, colorspaces, looks } = Result.getOrThrow(decodeConfig(yaml));
        const [look] = looks;
        assert.isDefined(look);
        assert.deepStrictEqual([search_path, roles.reference, looks.length, look.name], ['.', role, 1, 'Neutral']);
        assert.include(
            colorspaces.flatMap(({ name, aliases = [] }) => [name, ...aliases]),
            look.process_space,
        );
        assert.match(Option.getOrThrow(Record.get(files, look.transform.src)), /^TITLE "Neutral"\nLUT_3D_SIZE 2$/mv);
        assert.strictEqual(Record.values(files).filter((cube) => cube.includes('LUT_3D_SIZE')).length, cubes);
    });

    it('refuses a look without a name', () => {
        const error = Result.flatMap(identityOver(spaces.sRGB_Linear), (unnamed) => Ocio.config({ looks: { '': unnamed } })).pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual([error.reason._tag, error.subject], ['Domain', 'looks']);
    });
});
