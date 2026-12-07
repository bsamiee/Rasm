import { Array, Effect, FileSystem, Function, Option, Order, Path, Schema } from 'effect';
import { IconographyError } from '#/errors';
import { Master } from '#/master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CANONICAL = Order.Struct({ size: Order.Struct({ width: Order.Number, height: Order.Number }), digest: Order.String });

// --- [MODELS] --------------------------------------------------------------------------

const isMaster = Schema.is(Master);
const decodeStem = Schema.decodeOption(Schema.Trim.check(Schema.isPattern(/^[^/\\\0]+$/u)));

class Icon extends Schema.Class<Icon, { readonly brand: unique symbol }>('Icon')({
    masters: Schema.NonEmptyArray(Master).check(Schema.makeFilter((masters) => Array.window(masters, 2).every(([left, right]) => CANONICAL(left, right) <= 0), { expected: 'masters in canonical ascending size order' })),
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (...masters: Array.NonEmptyReadonlyArray<Master>): Icon => Icon.make({ masters: Array.sort(masters, CANONICAL) });

    static readonly fromFiles = (...filePaths: Array.NonEmptyReadonlyArray<string>) => Effect.forEach(filePaths, Master.fromFile, { concurrency: 'unbounded' }).pipe(Effect.map((loaded) => Icon.of(...loaded)));

    static readonly filterRegularFiles = <A>(items: readonly A[], pathOf: (item: A) => string) =>
        Effect.flatMap(FileSystem.FileSystem, (fs) =>
            Effect.filter(
                items,
                (item) =>
                    fs.stat(pathOf(item)).pipe(
                        Effect.map(({ type }) => type === 'File'),
                        Effect.catchReason('PlatformError', 'NotFound', Function.constant(Effect.succeed(false))),
                    ),
                { concurrency: 'unbounded' },
            ),
        );

    static readonly fromDirectory = Effect.fn('Icon.fromDirectory')(function* (directory: string, stem: string) {
        const name = yield* Effect.fromOption(decodeStem(stem), IconographyError.of({ _tag: 'Unsupported', detail: 'invalid stem' }, directory));
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const pattern = new RegExp(String.raw`^${RegExp.escape(name)}(?:-\d+)?\.svg$`, 'u');
        const candidates = (yield* fs.readDirectory(directory)).filter((file) => pattern.test(file)).map((file) => path.join(directory, file));
        const files = yield* Icon.filterRegularFiles(candidates, Function.identity).pipe(Effect.filterOrFail(Array.isArrayNonEmpty, IconographyError.of({ _tag: 'Unreadable', detail: `no ${name} svg master` }, directory)));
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
            Option.filter((limit) => limit !== Number.POSITIVE_INFINITY),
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
