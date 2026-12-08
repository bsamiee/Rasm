import { Array, Effect, Function, Option, Order, Record, Result, Schema } from 'effect';
import { IconographyError } from '#/errors';
import { Icon } from '#/source/icon';
import type { Master } from '#/source/master';
import { SpriteSheet } from '#/sprite/sheet';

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

    // --- [OPERATIONS]

    names(): readonly string[] {
        return Array.sort(Record.keys(this.icons), Order.String);
    }

    resolve(name: string, targetWidth?: number): Option.Option<Master> {
        return Option.map(Record.get(this.icons, name), (icon) => icon.select(targetWidth));
    }

    flagged(): Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<Master>> {
        return Record.filterMap(this.icons, ({ masters }) =>
            Result.liftPredicate(
                masters.filter(({ findings }) => Array.isReadonlyArrayNonEmpty(findings)),
                Array.isArrayNonEmpty,
                Function.constVoid,
            ),
        );
    }

    sprite(options?: { readonly names?: readonly string[]; readonly prefix?: string; readonly optimize?: boolean; readonly targetWidth?: number }) {
        const [selected, missing] = Array.partition(Array.dedupe(options?.names ?? this.names()), (name) => Option.match(this.resolve(name, options?.targetWidth), { onNone: () => Result.fail(name), onSome: (master) => Result.succeed([name, master] as const) }));
        return Array.match(missing, {
            onEmpty: () => SpriteSheet.build(Record.fromEntries(selected), options),
            onNonEmpty: (unknown) => IconographyError.of({ _tag: 'Missing', names: unknown }, 'catalog')(),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Catalog };
