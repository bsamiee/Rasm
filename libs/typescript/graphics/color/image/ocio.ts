import colorSpace from 'color-space';
import conformance from 'color-space/conformance.json' with { type: 'json' };
import { colorspace, config } from 'color-space/ocio';
import { type ColorSpace, RGBColorSpace, spaces, to } from 'colorjs.io/fn';
import { Array, Function, Option, Predicate, Record, Result, Schema } from 'effect';
import { Fnv1a } from 'effect/encoding';
import { type Document, type Node, YAMLMap, YAMLSeq, parseDocument } from 'yaml';
import { ColorError } from '#/errors';
import { Lut } from '#/image/lut';

// --- [VALUES] --------------------------------------------------------------------------

const RAMPS = Array.range(0, 255).flatMap((step) => [[1, 0, 0] as const, [0, 1, 0] as const, [0, 0, 1] as const, [1, 1, 1] as const].map(([r, g, b]) => [(r * step) / 255, (g * step) / 255, (b * step) / 255] as const));

const NATIVE = Record.keys(colorSpace).filter((id) => Predicate.isNotNull(colorspace(id)));

// --- [TYPES] ---------------------------------------------------------------------------

type Written = { readonly path: string; readonly text: string };

type Reference = NonNullable<Parameters<typeof colorspace>[1]>;

const Looks = Schema.Record(Schema.NonEmptyString, Schema.instanceOf(Lut));

class Ocio extends Schema.Class<Ocio, { readonly brand: unique symbol }>('Ocio')({ yaml: Schema.String, files: Schema.Record(Schema.String, Schema.String) }) {
    static readonly config = ({ looks, ...reference }: { readonly looks: typeof Looks.Type } & Reference): Result.Result<Ocio, ColorError> =>
        Result.gen(function* () {
            const named = yield* Result.mapError(decodeLooks(looks), ColorError.from({ _tag: 'Domain' }, 'looks'));
            const { document, colorspaces } = yield* Result.mapError(rebased(reference), ColorError.from({ _tag: 'Codec' }, 'color-space/ocio'));
            const held = new Map(yield* Result.all(Array.dedupe(Record.values(named).flatMap(({ input, output }) => [input, output])).map((space) => Result.map(expressed(document, space), (found) => [space, found] as const))));
            const nameOf = (space: ColorSpace) => held.get(space)?.name ?? space.name;
            const added = Record.collect(named, (name, lut) => {
                const file = written(lut, name);
                const back = nameOf(lut.output) === nameOf(lut.input) ? [] : [transform(document, 'ColorSpaceTransform', { src: nameOf(lut.output), dst: nameOf(lut.input) })];
                return { file, look: tagged(document, 'Look', { name, process_space: nameOf(lut.input), transform: grouped(document, [...sampled(document, lut, file), ...back]) }) };
            });
            colorspaces.push(...held.values().flatMap(({ entries }) => entries));
            document.set('search_path', '.');
            document.set('looks', document.createNode(added.map(({ look }) => look)));
            return Ocio.make({ yaml: document.toString(), files: Record.fromIterableWith([...held.values().flatMap(({ files }) => files), ...added.map(({ file }) => file)], ({ path, text: cube }) => [path, cube]) });
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLOR_SPACES]

const rebased = (reference: Reference) =>
    Result.gen(function* () {
        const document = parseDocument(config());
        const { root, roles, colorspaces, restated } = yield* Result.all({ root: decodeMap(document.value), roles: decodeMap(document.get('roles')), colorspaces: decodeColorspaces(document.get('colorspaces')), restated: decodeColorspaces(parseDocument(NATIVE.map((id) => colorspace(id, reference)).join('')).value) });
        const own = Record.fromIterableWith(restated, (entry) => [text(entry, 'name'), entry]);
        Array.getSomes(colorspaces.map((entry) => Option.map(Record.get(own, text(entry, 'name')), (stated) => ({ entry, stated })))).forEach(({ entry, stated }) => {
            stated.delete('family');
            entry.delete('to_scene_reference');
            Iterator.from(stated.pairs()).forEach((pair) => {
                entry.set(pair);
            });
        });
        Record.keys(Record.filter(own, (entry, name) => !entry.has('to_scene_reference') && name !== text(roles, 'reference'))).forEach((name) => {
            roles.set('reference', name);
            root.delete('description');
        });
        return { document, colorspaces };
    });

const native = Function.memoize((space: ColorSpace) => {
    const samples = Float64Array.from(RAMPS.flat());
    const bars = colorSpace['lab-d65'].range.map(([low, high]) => conformance.tolerance * (high - low));
    const seen = RAMPS.flatMap(([r, g, b]) => to({ space, coords: [r, g, b], alpha: 1 }, spaces.Lab_D65).coords);
    return Array.findFirst(NATIVE, (id) => colorSpace[id]['lab-d65'](samples).every((expected, index) => Math.abs(expected - (seen[index] ?? Number.NaN)) <= (bars[index % bars.length] ?? 0)));
});

const expressed = (document: Document, space: ColorSpace): Result.Result<{ readonly name: string; readonly entries: readonly YAMLMap[]; readonly files: readonly Written[] }, ColorError> =>
    Option.match(native(space), {
        onSome: (name) => Result.succeed({ name, entries: [], files: [] }),
        onNone: () =>
            Result.gen(function* () {
                const { input, held } = yield* Result.fromOption(Option.all({ input: Option.liftPredicate(space, isRgb), held: Array.findFirst(space.bases, (base) => Option.all({ output: Option.liftPredicate(base, isRgb), id: native(base) })) }), ColorError.from({ _tag: 'Domain' }, space.id));
                const { output, id } = held;
                const [forward, inverse] = yield* Result.all([Lut.of(Function.identity, { input, output, shaper: true }), Lut.of(Function.identity, { input: output, output: input, shaper: true })]);
                const files = [written(forward), written(inverse)] as const;
                const [into, from] = files;
                const entry = tagged(document, 'ColorSpace', {
                    name: space.name,
                    to_scene_reference: grouped(document, [...sampled(document, forward, into), transform(document, 'ColorSpaceTransform', { src: id, dst: 'reference' })]),
                    from_scene_reference: grouped(document, [transform(document, 'ColorSpaceTransform', { src: 'reference', dst: id }), ...sampled(document, inverse, from)]),
                });
                return { name: space.name, entries: [entry], files };
            }),
    });

// --- [TRANSFORMS]

const written = (lut: Lut, title?: string): Written => {
    const held = lut.toCube({ title });
    return { path: `${Fnv1a.hash64(held).toString(16)}.cube`, text: held };
};

const sampled = (document: Document, { lattice }: Lut, { path }: Written): readonly Node[] => [transform(document, 'FileTransform', { src: path, interpolation: 'linear' }), ...stretch(lattice.range).map((fields) => transform(document, 'MatrixTransform', fields))];

const stretch = (bounds: Lut['lattice']['range']) => {
    const axes = Array.makeBy(4, (channel) => bounds[channel] ?? ([0, 1] as const));
    return axes.every(([low, high]) => low === 0 && high === 1) ? [] : [{ matrix: axes.flatMap(([low, high], row) => Array.makeBy(4, (column) => (row === column ? high - low : 0))), offset: axes.map(([low]) => low) }];
};

const grouped = (document: Document, children: readonly Node[]) => (Predicate.isTupleOf(children, 1) ? children[0] : transform(document, 'GroupTransform', { children }));

const tagged = (document: Document, tag: string, fields: object) => Object.assign(document.createNode(fields), { tag });

const transform = (document: Document, tag: string, fields: object): Node => Object.assign(document.createNode(fields, { flow: true }), { tag });

const text = (map: YAMLMap, key: string) => decodeScalar(map.get(key)).value;

const isRgb = Schema.is(Schema.instanceOf(RGBColorSpace));

const decodeLooks = Schema.decodeResult(Looks, { onExcessProperty: 'error' });
const decodeScalar = Schema.decodeUnknownSync(Schema.Struct({ value: Schema.String }));
const decodeMap = Schema.decodeUnknownResult(Schema.instanceOf(YAMLMap));
const decodeColorspaces = Schema.decodeUnknownResult(Schema.instanceOf(YAMLSeq<YAMLMap>));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ocio };
