import { Length } from '@rasm/vector/primitives/length';
import { Array, Data, Option } from 'effect';
import { find, get, type PaperSize, series } from 'papersizes-guide';

// --- [TYPES] ---------------------------------------------------------------------------

class Paper extends Data.Class<{ readonly width: number; readonly height: number }> {
    static readonly named = (name: string): Option.Option<Paper> => Option.map(Option.fromNullOr(get(name)), ({ widthPt, heightPt }) => new Paper({ width: widthPt, height: heightPt }));

    static readonly series = (slug: string): readonly PaperSize[] => series(slug);

    format(tolerance: number): Option.Option<{ readonly size: PaperSize; readonly deviation: number; readonly rotated: boolean }> {
        return Option.liftThrowable(find)(this.width, this.height, { unit: 'pt', limit: 1 }).pipe(
            Option.flatMap(Array.head),
            Option.map(({ size, diffMm, rotated }) => ({ size, deviation: Length.to({ _tag: 'Absolute', value: diffMm, unit: 'mm' }, 'pt'), rotated })),
            Option.filter(({ deviation }) => deviation <= tolerance),
        );
    }

    weight(grammage: number): number {
        const meters = (points: number) => Length.to({ _tag: 'Absolute', value: points, unit: 'pt' }, 'mm') / 1000;
        return meters(this.width) * meters(this.height) * grammage;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paper };
