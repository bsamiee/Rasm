import { Array, Boolean, Effect, FileSystem, Function, Order, Path, Schema } from 'effect';
import { IconographyError } from '#/error';
import { Master } from '#/master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CANONICAL = Order.Struct({
    size: Order.Struct({ width: Order.Number, height: Order.Number }),
    digest: Order.String,
});

// --- [MODELS] --------------------------------------------------------------------------

const isMaster = Schema.is(Master);
const decodeStem = Schema.decodeOption(Schema.Trim.check(Schema.isPattern(/^[^/\\\0]+$/u)));

class Icon extends Schema.Class<Icon, { readonly brand: unique symbol }>('Icon')({
    masters: Schema.NonEmptyArray(Master).check(Schema.makeFilter((masters) => Array.window(masters, 2).every(([left, right]) => CANONICAL(left, right) <= 0), { expected: 'masters in canonical ascending size order' })),
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (...masters: Array.NonEmptyReadonlyArray<Master>): Icon => Icon.make({ masters: Array.sort(masters, CANONICAL) });

    static readonly fromFiles = (...filePaths: Array.NonEmptyReadonlyArray<string>) => Effect.forEach(filePaths, Master.fromFile, { concurrency: 'unbounded' }).pipe(Effect.map((loaded) => Icon.of(...loaded)));

    static readonly fromDirectory = Effect.fn('Icon.fromDirectory')(function* (directory: string, stem: string) {
        const name = yield* Effect.fromOption(decodeStem(stem), IconographyError.of({ _tag: 'Unsupported', detail: 'invalid stem' }, directory));
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const pattern = new RegExp(String.raw`^${RegExp.escape(name)}(?:-\d+)?\.svg$`, 'u');
        const candidates = (yield* fs.readDirectory(directory)).filter((file) => pattern.test(file)).map((file) => path.join(directory, file));
        const files = yield* Effect.filter(
            candidates,
            (file) =>
                fs.stat(file).pipe(
                    Effect.map(({ type }) => type === 'File'),
                    Effect.catchReason('PlatformError', 'NotFound', Function.constant(Effect.succeed(false))),
                ),
            { concurrency: 'unbounded' },
        ).pipe(Effect.filterOrFail(Array.isArrayNonEmpty, IconographyError.of({ _tag: 'Unreadable', detail: `no ${name} svg master` }, directory)));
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
        return Boolean.match(targetWidth === undefined || targetWidth === Number.POSITIVE_INFINITY, {
            onTrue: () => this.largest,
            onFalse: () => {
                const limit = targetWidth ?? 0;
                const fitting = this.masters.filter(({ size: { width } }) => width <= limit);
                return Array.isArrayNonEmpty(fitting)
                    ? Array.max(
                          fitting,
                          Order.mapInput(Order.Tuple([Order.Number, Order.Number]), ({ size: { width } }) => [Math.floor(limit / width) * width, width] as const),
                      )
                    : this.smallest;
            },
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
