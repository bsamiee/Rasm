import { Array, Effect, FileSystem, Function, Option, Order, Path, Record, Result, Schema } from 'effect';
import { IconographyError } from '#/error';
import { Icon } from '#/icon';
import { Master } from '#/master';
import { Sprite } from '#/sprite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SVG_FILE_PATTERN = /^(?<stem>.+?)(?:-\d+)?\.svg$/u;

// --- [MODELS] --------------------------------------------------------------------------

class Catalog extends Schema.Class<Catalog, { readonly brand: unique symbol }>('Catalog')({
    icons: Schema.Record(Schema.NonEmptyString, Icon),
}) {
    // --- [CONSTRUCTORS]

    static readonly fromDirectory = Effect.fn('Catalog.fromDirectory')(function* (directory: string) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const entries = yield* fs.readDirectory(directory);
        const matched = Array.filterMap(entries, (file) => {
            const match = SVG_FILE_PATTERN.exec(file);
            const stem = match?.groups?.['stem'];
            return stem !== undefined && stem.length > 0 ? Result.succeed({ stem, filePath: path.join(directory, file) }) : Result.failVoid;
        });
        const regularFiles = yield* Effect.filter(
            matched,
            ({ filePath }) =>
                fs.stat(filePath).pipe(
                    Effect.map(({ type }) => type === 'File'),
                    Effect.catchReason('PlatformError', 'NotFound', Function.constant(Effect.succeed(false))),
                ),
            { concurrency: 'unbounded' },
        );
        const grouped = Array.sortWith(Record.toEntries(Array.groupBy(regularFiles, ({ stem }) => stem)), ([stem]) => stem, Order.String);
        const loaded = yield* Effect.forEach(
            grouped,
            ([stem, items]) =>
                Effect.forEach(items, ({ filePath }) => Master.fromFile(filePath), { concurrency: 'unbounded' }).pipe(
                    Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, IconographyError.of({ _tag: 'Unreadable', detail: `no ${stem} svg master` }, directory)),
                    Effect.map((masters) => [stem, Icon.of(...masters)] as const),
                ),
            { concurrency: 'unbounded' },
        );
        return Catalog.make({ icons: Record.fromEntries(loaded) });
    });

    // --- [ACCESSORS]

    get names(): readonly string[] {
        return Array.sort(Record.keys(this.icons), Order.String);
    }

    get(name: string): Option.Option<Icon> {
        return Record.get(this.icons, name);
    }

    resolve(name: string, targetWidth?: number): Option.Option<Master> {
        return Option.map(this.get(name), (icon) => icon.select(targetWidth));
    }

    // --- [OPERATIONS]

    findings(): Record.ReadonlyRecord<string, readonly (typeof Master.Finding.Type)[]> {
        return Record.map(this.icons, (icon) => icon.masters.flatMap((master) => master.findings));
    }

    sprite(options?: { readonly names?: readonly string[]; readonly prefix?: string; readonly optimize?: boolean; readonly targetWidth?: number }) {
        const selected = options?.names === undefined ? this.icons : Record.filter(this.icons, (_, key) => options.names?.includes(key) === true);
        const masters = Record.map(selected, (icon) => icon.select(options?.targetWidth));
        return Sprite.build(masters, {
            ...(options?.prefix === undefined ? {} : { prefix: options.prefix }),
            ...(options?.optimize === undefined ? {} : { optimize: options.optimize }),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Catalog };
