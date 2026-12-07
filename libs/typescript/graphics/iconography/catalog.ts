import { Array, Effect, FileSystem, Option, Order, Path, Record, Result, Schema, Struct } from 'effect';
import { IconographyError } from '#/errors';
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
            const stem = SVG_FILE_PATTERN.exec(file)?.groups?.['stem'];
            return stem !== undefined && stem.length > 0 ? Result.succeed({ stem, filePath: path.join(directory, file) }) : Result.failVoid;
        });
        const regularFiles = yield* Icon.filterRegularFiles(matched, Struct.get('filePath'));
        const grouped = Array.sortWith(Record.toEntries(Array.groupBy(regularFiles, Struct.get('stem'))), ([stem]) => stem, Order.String);
        const loaded = yield* Effect.forEach(grouped, ([stem, [first, ...rest]]) => Effect.all([Master.fromFile(first.filePath), ...rest.map(({ filePath }) => Master.fromFile(filePath))], { concurrency: 'unbounded' }).pipe(Effect.map(([head, ...tail]) => [stem, Icon.of(head, ...tail)] as const)), {
            concurrency: 'unbounded',
        });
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

    findings(): Record.ReadonlyRecord<string, readonly Master['findings'][number][]> {
        return Record.map(this.icons, (icon) => icon.masters.flatMap((master) => master.findings));
    }

    sprite(options?: { readonly names?: readonly string[]; readonly prefix?: string; readonly optimize?: boolean; readonly targetWidth?: number }) {
        const missing = options?.names?.find((name) => !Record.has(this.icons, name));
        const selected = options?.names === undefined ? this.icons : Record.filter(this.icons, (_, key) => options.names?.includes(key) === true);
        return missing === undefined
            ? Sprite.build(
                  Record.map(selected, (icon) => icon.select(options?.targetWidth)),
                  { ...(options?.prefix === undefined ? {} : { prefix: options.prefix }), ...(options?.optimize === undefined ? {} : { optimize: options.optimize }) },
              )
            : IconographyError.of({ _tag: 'Unsupported', detail: `unknown catalog icon '${missing}'` }, 'catalog')();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Catalog };
