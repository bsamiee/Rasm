import { Array, Effect, FileSystem, Option, Order, Path, Record, Result, Schema, Struct } from 'effect';
import { IconographyError } from '#/errors';
import { Master } from '#/master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CANONICAL = Order.Struct({ size: Order.Struct({ width: Order.Number, height: Order.Number }), digest: Order.String });
const MASTER_FILE = /^(?<stem>.+?)(?:-\d+)?\.svg$/u;

// --- [MODELS] --------------------------------------------------------------------------

const isMaster = Schema.is(Master);

class Icon extends Schema.Class<Icon, { readonly brand: unique symbol }>('Icon')({
    masters: Schema.NonEmptyArray(Master).check(Schema.makeFilter((masters) => Array.window(masters, 2).every(([left, right]) => CANONICAL(left, right) <= 0), { expected: 'masters in canonical ascending size order' })),
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (...masters: Array.NonEmptyReadonlyArray<Master>): Icon => Icon.make({ masters: Array.sort(masters, CANONICAL) });

    static readonly fromFiles = (...filePaths: Array.NonEmptyReadonlyArray<string>) => Effect.forEach(filePaths, Master.fromFile, { concurrency: 'unbounded' }).pipe(Effect.map((loaded) => Icon.of(...loaded)));

    static readonly files = Effect.fn('Icon.files')(function* (directory: string) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const named = Array.filterMap(yield* fs.readDirectory(directory), (file) => {
            const stem = MASTER_FILE.exec(file)?.groups?.['stem'];
            return stem === undefined ? Result.failVoid : Result.succeed({ stem, filePath: path.join(directory, file) });
        });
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
        const files = yield* Effect.fromOption(Record.get(yield* Icon.files(directory), stem), IconographyError.of({ _tag: 'Unreadable', detail: `no ${stem} svg master` }, directory));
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

    static readonly resolve = (source: Master | Icon, targetWidth?: number): Master => (isMaster(source) ? source : source.select(targetWidth));

    select(targetWidth?: number): Master {
        return Option.fromUndefinedOr(targetWidth).pipe(
            Option.flatMap((limit) =>
                Option.liftPredicate(
                    this.masters.filter(({ size: { width } }) => width <= limit),
                    Array.isArrayNonEmpty,
                ).pipe(
                    Option.map((fitting) =>
                        Array.max(
                            fitting,
                            Order.mapInput(Order.Tuple([Order.Number, Order.Number]), ({ size: { width } }) => [Math.floor(limit / width) * width, width] as const),
                        ),
                    ),
                    Option.orElseSome(() => this.smallest),
                ),
            ),
            Option.getOrElse(() => this.largest),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
