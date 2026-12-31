import { Array, Effect, FileSystem, Option, Order, Path, Record, Result, Schema, SchemaTransformation, Struct } from 'effect';
import { IconographyError } from '#/errors';
import { Master } from '#/source/master';

// --- [VALUES] --------------------------------------------------------------------------

const BY_SIZE = Order.Struct({ size: Order.Struct({ width: Order.Number, height: Order.Number }), source: Order.String });

// --- [TYPES] ---------------------------------------------------------------------------

const Size = Schema.Int.check(Schema.isGreaterThan(0));

const FileName = Schema.Union([Schema.TemplateLiteralParser([Schema.NonEmptyString, '-', Size, '.svg']), Schema.TemplateLiteralParser([Schema.NonEmptyString, '.svg'])]).pipe(
    Schema.decodeTo(
        Schema.Struct({ stem: Schema.NonEmptyString, size: Schema.Option(Size) }).check(Schema.makeFilter(({ stem, size }) => Option.isSome(size) || !isSized(stem), { expected: 'a size beside a stem that ends in one' })),
        SchemaTransformation.transform({ decode: (parts) => (parts.length === 4 ? { stem: parts[0], size: Option.some(parts[2]) } : { stem: parts[0], size: Option.none() }), encode: ({ stem, size }) => Option.match(size, { onNone: () => [stem, '.svg'] as const, onSome: (px) => [stem, '-', px, '.svg'] as const }) }),
    ),
);

class IconFamily extends Schema.Class<IconFamily, { readonly brand: unique symbol }>('IconFamily')({ masters: Schema.NonEmptyArray(Master).check(Schema.makeFilter((masters) => Array.window(masters, 2).every(([left, right]) => BY_SIZE(left, right) <= 0), { expected: 'masters in ascending size order' })) }) {
    static readonly FileName = FileName;

    static readonly of = (...masters: Array.NonEmptyReadonlyArray<Master>): IconFamily => IconFamily.make({ masters: Array.sort(masters, BY_SIZE) });
    static readonly parse = (svg: string | Uint8Array): Result.Result<IconFamily, IconographyError> => Result.map(Master.parse(svg), (master) => IconFamily.of(master));
    static readonly fromFiles = (...files: Array.NonEmptyReadonlyArray<string>) => Effect.map(Effect.forEach(files, readMaster, { concurrency: 'unbounded' }), (masters) => IconFamily.of(...masters));

    static readonly findFiles = Effect.fn('IconFamily.findFiles')(function* (directory: string) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const svgFiles = Array.getSomes((yield* fs.readDirectory(directory)).map((name) => Option.map(readName(name), ({ stem }) => ({ stem, file: path.join(directory, name) }))));
        const regular = yield* Effect.filter(
            svgFiles,
            ({ file }) =>
                fs.stat(file).pipe(
                    Effect.map(({ type }) => type === 'File'),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                ),
            { concurrency: 'unbounded' },
        );
        return Record.map(Array.groupBy(regular, Struct.get('stem')), Array.map(Struct.get('file')));
    });

    static readonly load = Effect.fn('IconFamily.load')(function* (file: string) {
        const { basename, dirname } = yield* Path.Path;
        const { stem } = yield* Effect.fromOption(readName(basename(file)), IconographyError.from({ _tag: 'Attribute', name: 'file', value: file }, file));
        const drawings = yield* Effect.fromOption(Record.get(yield* IconFamily.findFiles(dirname(file)), stem), IconographyError.from({ _tag: 'Missing', names: [stem] }, file));
        return yield* IconFamily.fromFiles(...drawings);
    });

    static readonly loadLibrary = Effect.fn('IconFamily.loadLibrary')(function* (directory: string, names?: readonly string[]) {
        const files = yield* IconFamily.findFiles(directory);
        const missing = Array.difference(names ?? [], Record.keys(files));
        yield* Array.isArrayNonEmpty(missing) ? IconographyError.of({ _tag: 'Missing', names: missing }, directory) : Effect.void;
        const requested = names === undefined ? undefined : new Set(names);
        const selection = requested === undefined ? files : Record.filter(files, (_, name) => requested.has(name));
        return yield* Effect.all(
            Record.map(selection, (drawings) => IconFamily.fromFiles(...drawings)),
            { concurrency: 'unbounded' },
        );
    });

    select(targetWidth = Number.POSITIVE_INFINITY): Master {
        const sizes = this.masters.values().map((master) => ({ master, width: master.size.width }));
        const candidates = Array.takeWhile(sizes, ({ width }) => width <= targetWidth).map(({ master, width }) => ({ master, width, pixels: Math.floor(targetWidth / width) * width }));
        return Array.isArrayNonEmpty(candidates) ? Array.max(candidates, Order.Struct({ pixels: Order.Number, width: Order.Number })).master : Array.headNonEmpty(this.masters);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSized = Schema.is(Schema.TemplateLiteral([Schema.String, '-', Size]));
const readName = Schema.decodeUnknownOption(FileName);

const readMaster = Effect.fnUntraced(function* (file: string) {
    const [fs, { basename }] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const opticalSize = Option.flatMap(readName(basename(file)), Struct.get('size'));
    return yield* Effect.fromResult(Master.parse(yield* fs.readFile(file), { sourcePath: Option.some(file), opticalSize }));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { IconFamily };
