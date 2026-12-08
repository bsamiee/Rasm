import { Array, Effect, Option, Order, Record, Result, Schema } from 'effect';
import { IconographyError } from '#/errors';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import { Sprite } from '#/sprite';

// --- [MODELS] --------------------------------------------------------------------------

class Catalog extends Schema.Class<Catalog, { readonly brand: unique symbol }>('Catalog')({
    icons: Schema.Record(Schema.NonEmptyString, Icon),
}) {
    // --- [CONSTRUCTORS]

    static readonly fromDirectory = Effect.fn('Catalog.fromDirectory')(function* (directory: string) {
        return Catalog.make({
            icons: yield* Effect.all(
                Record.map(yield* Icon.files(directory), (files) => Icon.fromFiles(...files)),
                { concurrency: 'unbounded' },
            ),
        });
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

    findings(): Record.ReadonlyRecord<string, Master['findings']> {
        return Record.map(this.icons, (icon) => icon.masters.flatMap((master) => master.findings));
    }

    sprite(options?: { readonly names?: readonly string[]; readonly prefix?: string; readonly optimize?: boolean; readonly targetWidth?: number }) {
        const [selected, missing] = Array.partition(options?.names ?? this.names, (name) => Option.match(this.resolve(name, options?.targetWidth), { onNone: () => Result.fail(name), onSome: (master) => Result.succeed([name, master] as const) }));
        return Array.match(missing, {
            onEmpty: () => Sprite.build(Record.fromEntries(selected), options),
            onNonEmpty: (unknown) => IconographyError.of({ _tag: 'Unsupported', detail: `unknown catalog icons ${unknown.join(', ')}` }, 'catalog')(),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Catalog };
