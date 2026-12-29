import type { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Array, Data, Option, Record } from 'effect';
import { find, get, type PaperSize, series } from 'papersizes-guide';

// --- [TYPES] ---------------------------------------------------------------------------

class Paper extends Data.Class<typeof Box.Size.Type> {
    static readonly byName = (name: string): Option.Option<Paper> => Option.map(Option.fromNullOr(get(name)), inPoints);

    static readonly series = (slug: string): Record.ReadonlyRecord<string, Paper> => Record.fromIterableWith(series(slug), (size) => [size.name, inPoints(size)]);

    format(tolerance: number): Option.Option<{ readonly size: PaperSize; readonly deviation: number; readonly rotated: boolean }> {
        return Option.liftThrowable(find)(this.width, this.height, { unit: 'pt', limit: 1 }).pipe(
            Option.flatMap(Array.head),
            Option.map(({ size, diffMm, rotated }) => ({ size, deviation: Length.of(diffMm, 'mm').to('pt'), rotated })),
            Option.filter(({ deviation }) => deviation <= tolerance),
        );
    }

    weight(grammage: number): number {
        const meters = (points: number) => Length.of(points, 'pt').to('mm') / 1000;
        return meters(this.width) * meters(this.height) * grammage;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const inPoints = ({ widthPt, heightPt }: PaperSize): Paper => new Paper({ width: widthPt, height: heightPt });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paper };
