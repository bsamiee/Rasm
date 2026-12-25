import type { Duration } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type KeyOf<Row, Value> = { readonly [Key in keyof Row]-?: Row[Key] extends Value ? Key : never }[keyof Row];

interface Track<Row> {
    readonly rows: readonly Row[];
    readonly x: KeyOf<NoInfer<Row>, Date>;
    readonly y: KeyOf<NoInfer<Row>, number>;
    readonly series?: KeyOf<NoInfer<Row>, string> | ((row: Row) => string);
    readonly window: Duration.Input;
    readonly range?: readonly number[];
    readonly padding?: number;
    readonly momentum?: number;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Track };
