import { Array, Effect, FileSystem, Order, Path, Record, Result, Schema, Struct } from 'effect';
import { IconographyError } from '#/errors';
import { Master } from '#/source/master';
import { MasterFile } from '#/source/master-file';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CANONICAL = Order.Struct({ size: Order.Struct({ width: Order.Number, height: Order.Number }), digest: Order.String });

// --- [MODELS] --------------------------------------------------------------------------

class Icon extends Schema.Class<Icon, { readonly brand: unique symbol }>('Icon')({
    masters: Schema.NonEmptyArray(Master).check(Schema.makeFilter((masters) => Array.window(masters, 2).every(([left, right]) => CANONICAL(left, right) <= 0), { expected: 'masters in canonical ascending size order' })),
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (...masters: Array.NonEmptyReadonlyArray<Master>): Icon => Icon.make({ masters: Array.sort(masters, CANONICAL) });

    static readonly fromFiles = (...filePaths: Array.NonEmptyReadonlyArray<string>) => Effect.forEach(filePaths, Master.fromFile, { concurrency: 'unbounded' }).pipe(Effect.map((loaded) => Icon.of(...loaded)));

    static readonly files = Effect.fn('Icon.files')(function* (directory: string) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const named = Array.filterMap(yield* fs.readDirectory(directory), (file) => Result.map(decodeMasterName(file), ({ stem }) => ({ stem, filePath: path.join(directory, file) })));
        const regular = yield* Effect.filter(
            named,
            ({ filePath }) =>
                fs.stat(filePath).pipe(
                    Effect.map(({ type }) => type === 'File'),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                ),
            { concurrency: 'unbounded' },
        );
        return Record.map(Array.groupBy(regular, Struct.get('stem')), Array.map(Struct.get('filePath')));
    });

    static readonly fromDirectory = Effect.fn('Icon.fromDirectory')(function* (directory: string, stem: string) {
        const files = yield* Effect.fromOption(Record.get(yield* Icon.files(directory), stem), IconographyError.from({ _tag: 'Missing', names: [stem] }, directory));
        return yield* Icon.fromFiles(...files);
    });

    // --- [ACCESSORS]

    get largest(): Master {
        return Array.lastNonEmpty(this.masters);
    }
    get smallest(): Master {
        return Array.headNonEmpty(this.masters);
    }

    // --- [OPERATIONS]

    select(targetWidth = Number.POSITIVE_INFINITY): Master {
        return Array.match(
            Array.takeWhile(this.masters, ({ size }) => size.width <= targetWidth),
            {
                onEmpty: () => this.smallest,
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

const decodeMasterName = Schema.decodeUnknownResult(MasterFile.Name);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
