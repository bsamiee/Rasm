import { Array, Effect, FileSystem, Option, Order, Path, Record, Result, Schema, Struct } from 'effect';
import { IconographyError } from '#/errors';
import { Master } from '#/source/master';
import { MasterName } from '#/source/master-name';

// --- [TYPES] ---------------------------------------------------------------------------

class IconFamily extends Schema.Class<IconFamily, { readonly brand: unique symbol }>('IconFamily')({ masters: Schema.NonEmptyArray(Master).check(Schema.makeFilter((masters) => Array.window(masters, 2).every(([left, right]) => BY_SIZE(left, right) <= 0), { expected: 'masters in ascending size order' })) }) {
    static readonly of = (...masters: Array.NonEmptyReadonlyArray<Master>): IconFamily => IconFamily.make({ masters: Array.sort(masters, BY_SIZE) });

    static readonly fromFiles = (...files: Array.NonEmptyReadonlyArray<string>) => Effect.map(Effect.forEach(files, Master.fromFile, { concurrency: 'unbounded' }), (masters) => IconFamily.of(...masters));

    static readonly fromDirectory = Effect.fn('IconFamily.fromDirectory')(function* (directory: string, stem: string) {
        const files = yield* Effect.fromOption(Record.get(yield* filesByStem(directory), stem), IconographyError.from({ _tag: 'Missing', names: [stem] }, directory));
        return yield* IconFamily.fromFiles(...files);
    });

    static readonly library = Effect.fn('IconFamily.library')(function* (directory: string, names?: readonly string[]) {
        const files = yield* filesByStem(directory);
        const [found, missing] = Array.partition(names ?? Record.keys(files), (name) =>
            Record.get(files, name).pipe(
                Option.map((held) => [name, held] as const),
                Result.fromOption(() => name),
            ),
        );
        yield* Array.isArrayNonEmpty(missing) ? IconographyError.of({ _tag: 'Missing', names: missing }, directory) : Effect.void;
        return yield* Effect.all(
            Record.map(Record.fromEntries(found), (held) => IconFamily.fromFiles(...held)),
            { concurrency: 'unbounded' },
        );
    });

    select(targetWidth = Number.POSITIVE_INFINITY): Master {
        return Array.match(
            Array.takeWhile(this.masters, ({ size }) => size.width <= targetWidth),
            {
                onEmpty: () => Array.headNonEmpty(this.masters),
                onNonEmpty: (fitting) =>
                    Array.max(
                        fitting,
                        Order.mapInput(Order.Tuple([Order.Number, Order.Number]), ({ size: { width } }) => [Math.floor(targetWidth / width) * width, width] as const),
                    ),
            },
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const BY_SIZE = Order.Struct({ size: Order.Struct({ width: Order.Number, height: Order.Number }), source: Order.String });

const decodeMasterName = Schema.decodeUnknownResult(MasterName);

const filesByStem = Effect.fnUntraced(function* (directory: string) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const named = Array.filterMap(yield* fs.readDirectory(directory), (file) => Result.map(decodeMasterName(file), ({ stem }) => ({ stem, file: path.join(directory, file) })));
    const regular = yield* Effect.filter(
        named,
        ({ file }) =>
            fs.stat(file).pipe(
                Effect.map(({ type }) => type === 'File'),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
            ),
        { concurrency: 'unbounded' },
    );
    return Record.map(Array.groupBy(regular, Struct.get('stem')), Array.map(Struct.get('file')));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconFamily };
