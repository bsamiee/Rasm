import { Array, Effect, FileSystem, Order, Path, Schema } from 'effect';
import { IconographyError } from '#/error';
import { Master } from '#/source/master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BY_WIDTH = Order.mapInput(Order.Number, ({ size }: Master) => size.width);
const CANONICAL = Order.combineAll([BY_WIDTH, Order.mapInput(Order.Number, ({ size }: Master) => size.height), Order.mapInput(Order.String, ({ digest }: Master) => digest)]);
const INVALID_STEM = /[/\\\0]/u;

// --- [MODELS] --------------------------------------------------------------------------

class Icon extends Schema.Class<Icon, { readonly brand: unique symbol }>('Icon')({
    masters: Schema.NonEmptyArray(Master).check(Schema.makeFilter((masters) => Array.window(masters, 2).every(([left, right]) => CANONICAL(left, right) <= 0), { expected: 'masters in canonical ascending size order' })),
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (...masters: Array.NonEmptyReadonlyArray<Master>) => Icon.make({ masters: Array.sort(masters, CANONICAL) });

    static readonly fromFiles = (...filePaths: Array.NonEmptyReadonlyArray<string>) => Effect.forEach(filePaths, Master.fromFile, { concurrency: 'unbounded' }).pipe(Effect.map((loaded) => Icon.of(...loaded)));

    static readonly fromDirectory = Effect.fn('Icon.fromDirectory')(function* (directory: string, stem: string) {
        const name = stem.trim();
        if (name.length === 0 || INVALID_STEM.test(name)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'invalid stem' }, directory)();
        }
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const pattern = new RegExp(String.raw`^${RegExp.escape(name)}(?:-\d+)?\.svg$`, 'u');
        const entries = (yield* fs.readDirectoryEntries(directory)).filter((entry) => pattern.test(entry.name));
        const files = yield* Effect.filter(entries, (entry) => {
            if (entry.type === 'File') {
                return Effect.succeed(true);
            }
            if (entry.type !== 'SymbolicLink' && entry.type !== 'Unknown') {
                return Effect.succeed(false);
            }
            return fs.stat(path.join(directory, entry.name)).pipe(
                Effect.map(({ type }) => type === 'File'),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
            );
        });
        if (!Array.isReadonlyArrayNonEmpty(files)) {
            return yield* IconographyError.of({ _tag: 'Unreadable', detail: `no ${name} svg master` }, directory)();
        }
        return yield* Icon.fromFiles(...Array.map(files, ({ name: file }) => path.join(directory, file)));
    });

    // --- [ACCESSORS]

    get largest(): Master {
        return Array.lastNonEmpty(this.masters);
    }

    get smallest(): Master {
        return Array.headNonEmpty(this.masters);
    }

    // --- [OPERATIONS]

    select(targetWidth?: number): Master {
        if (targetWidth === undefined || targetWidth === Number.POSITIVE_INFINITY) {
            return this.largest;
        }
        if (!Number.isFinite(targetWidth) || targetWidth <= 0) {
            return this.smallest;
        }
        const fitting = this.masters.filter(({ size: { width } }) => width <= targetWidth);
        return Array.isReadonlyArrayNonEmpty(fitting)
            ? Array.max(
                  fitting,
                  Order.combine(
                      Order.mapInput(Order.Number, ({ size: { width } }) => Math.floor(targetWidth / width) * width),
                      BY_WIDTH,
                  ),
              )
            : this.smallest;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icon };
