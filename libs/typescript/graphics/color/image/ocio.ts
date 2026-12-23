import colorSpace from 'color-space';
import conformance from 'color-space/conformance.json' with { type: 'json' };
import { colorspace, config } from 'color-space/ocio';
import { type ColorSpace, RGBColorSpace, spaces, to } from 'colorjs.io/fn';
import { Array, Function, Hash, Option, Predicate, Record, Result, Schema, pipe } from 'effect';
import { type Document, type Node, YAMLMap, YAMLSeq, parseDocument } from 'yaml';
import { ColorError } from '#/errors';
import { Lut } from '#/image/lut';
import { Raster } from '#/image/raster';

// --- [VALUES] --------------------------------------------------------------------------

const PIXELS = Float64Array.from(Raster.ramps.flat());

const BARS = Array.flatMap(Raster.ramps, () => colorSpace['lab-d65'].range.map(([low, high]) => conformance.tolerance * (high - low)));

const NATIVE = Record.keys(colorSpace).filter((id) => Predicate.isNotNull(colorspace(id)));

// --- [TYPES] ---------------------------------------------------------------------------

type Cube = readonly [path: string, text: string];

const Looks = Schema.Record(Schema.NonEmptyString, Schema.instanceOf(Lut));

class Ocio extends Schema.Class<Ocio, { readonly brand: unique symbol }>('Ocio')({ yaml: Schema.String, files: Schema.Record(Schema.String, Schema.String) }) {
    static readonly config = ({ looks, ...options }: { readonly looks: typeof Looks.Type } & NonNullable<Parameters<typeof colorspace>[1]>): Result.Result<Ocio, ColorError> =>
        Result.gen(function* () {
            const named = yield* decodeLooks(looks).pipe(Result.mapError(ColorError.from({ _tag: 'Domain' }, 'looks')));
            const document = parseDocument(config());
            const { root, roles, listed, stated } = yield* Result.all({ root: decodeMap(document.value), roles: decodeMap(document.get('roles')), listed: decodeColorspaces(document.get('colorspaces')), stated: decodeColorspaces(parseDocument(NATIVE.map((id) => colorspace(id, options)).join('')).value) }).pipe(
                Result.mapError(ColorError.from({ _tag: 'Codec' }, 'color-space/ocio')),
            );
            const rebased = Record.fromIterableWith(stated, (entry) => [text(entry, 'name'), entry]);
            Array.getSomes(listed.map((entry) => Option.map(Record.get(rebased, text(entry, 'name')), (own) => ({ entry, own })))).forEach(({ entry, own }) => {
                own.delete('family');
                entry.delete('to_scene_reference');
                Iterator.from(own.pairs()).forEach((pair) => {
                    entry.set(pair);
                });
            });
            Record.keys(Record.filter(rebased, (entry, name) => !entry.has('to_scene_reference') && name !== text(roles, 'reference'))).forEach((name) => {
                roles.set('reference', name);
                root.delete('description');
            });
            const express = Function.memoize((space: ColorSpace): Result.Result<{ readonly name: string; readonly entry: Option.Option<YAMLMap>; readonly files: readonly Cube[] }, ColorError> =>
                Option.match(native(space), {
                    onSome: (id) => Result.succeed({ name: id, entry: Option.none(), files: [] }),
                    onNone: () =>
                        Result.gen(function* () {
                            const [input, [ancestor, id]] = yield* Result.fromOption(
                                Option.all([Option.liftPredicate(space, isRgb), Array.findFirst(space.bases, (base) => Option.flatMap(Option.liftPredicate(base, isRgb), (rgb) => Option.map(native(rgb), (found) => [rgb, found] as const)))]),
                                ColorError.from({ _tag: 'Domain' }, space.id),
                            );
                            const [forward, inverse] = yield* Result.all([Lut.of(Function.identity, { input, output: ancestor, shaper: true }), Lut.of(Function.identity, { input: ancestor, output: input, shaper: true })]);
                            const into = written(forward);
                            const from = written(inverse);
                            return {
                                name: space.name,
                                entry: Option.some(
                                    Object.assign(
                                        document.createNode({
                                            name: space.name,
                                            to_scene_reference: grouped(document, Array.append(lattice(document, forward, into), transform(document, 'ColorSpaceTransform', { src: id, dst: 'reference' }))),
                                            from_scene_reference: grouped(document, Array.prepend(lattice(document, inverse, from), transform(document, 'ColorSpaceTransform', { src: 'reference', dst: id }))),
                                        }),
                                        { tag: 'ColorSpace' },
                                    ),
                                ),
                                files: [into, from],
                            };
                        }),
                }),
            );
            const expressed = yield* Result.all(Array.dedupe(Record.values(named).flatMap(({ input, output }) => [input, output])).map(express));
            listed.push(...expressed.flatMap(({ entry }) => Option.toArray(entry)));
            const added = yield* Result.all(
                Record.collect(named, (name, lut) =>
                    Result.all([express(lut.input), express(lut.output)]).pipe(
                        Result.map(([input, output]) => {
                            const file = written(lut, name);
                            const back = output.name === input.name ? [] : [transform(document, 'ColorSpaceTransform', { src: output.name, dst: input.name })];
                            return { file, look: Object.assign(document.createNode({ name, process_space: input.name, transform: grouped(document, Array.appendAll(lattice(document, lut, file), back)) }), { tag: 'Look' }) };
                        }),
                    ),
                ),
            );
            document.set('search_path', '.');
            document.set('looks', document.createNode(added.map(({ look }) => look)));
            return Ocio.make({ yaml: document.toString(), files: Record.fromEntries([...expressed.flatMap(({ files }) => files), ...added.map(({ file }) => file)]) });
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const text = (map: YAMLMap, key: string) => decodeScalar(map.get(key)).value;

const isRgb = Schema.is(Schema.instanceOf(RGBColorSpace));

const native = (space: ColorSpace) => {
    const held = Array.zip(
        Raster.ramps.flatMap(([r, g, b]) => to({ space, coords: [r, g, b], alpha: 1 }, spaces.Lab_D65).coords),
        BARS,
    );
    return Array.findFirst(NATIVE, (id) => Array.zip(colorSpace[id]['lab-d65'](PIXELS), held).every(([expected, [lab, bar]]) => lab !== null && Math.abs(expected - lab) <= bar));
};

const written = (lut: Lut, title?: string): Cube => {
    const cube = lut.toCube(title === undefined ? {} : { title });
    return [`${(Hash.string(cube) >>> 0).toString(16)}.cube`, cube];
};

const lattice = (document: Document, lut: Lut, [src]: Cube) =>
    pipe(
        Array.of(transform(document, 'FileTransform', { src, interpolation: 'linear' })),
        Array.prependAll(
            stretch(lut.lattice.domain).pipe(
                Option.map((fields) => transform(document, 'MatrixTransform', { ...fields, direction: 'inverse' })),
                Option.toArray,
            ),
        ),
        Array.appendAll(
            stretch(lut.lattice.range).pipe(
                Option.map((fields) => transform(document, 'MatrixTransform', fields)),
                Option.toArray,
            ),
        ),
    );

const stretch = (bounds: Lut['lattice']['domain']) =>
    Option.map(
        Option.liftPredicate(bounds, (held) => !held.every(([low, high]) => low === 0 && high === 1)),
        (held) => {
            const axes = Array.makeBy(4, (channel) => Array.get(held, channel));
            return { matrix: axes.flatMap((axis, row) => Array.makeBy(4, (column) => (row === column ? Option.match(axis, { onNone: () => 1, onSome: ([low, high]) => high - low }) : 0))), offset: axes.map(Option.match({ onNone: () => 0, onSome: ([low]) => low })) };
        },
    );

const grouped = (document: Document, children: Array.NonEmptyReadonlyArray<Node>) => (Predicate.isTupleOf(children, 1) ? children[0] : transform(document, 'GroupTransform', { children }));

const transform = (document: Document, tag: string, fields: object): Node => Object.assign(document.createNode(fields, { flow: true }), { tag });

const decodeLooks = Schema.decodeResult(Looks, { onExcessProperty: 'error' });
const decodeScalar = Schema.decodeUnknownSync(Schema.Struct({ value: Schema.String }));
const decodeMap = Schema.decodeUnknownResult(Schema.instanceOf(YAMLMap));
const decodeColorspaces = Schema.decodeUnknownResult(Schema.instanceOf(YAMLSeq<YAMLMap>));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ocio };
