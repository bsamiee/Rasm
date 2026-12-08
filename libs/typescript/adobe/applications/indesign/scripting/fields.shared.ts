import type { Record } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Fields<Host, Computed extends string = never> = Partial<Record.ReadonlyRecord<Extract<keyof Host, string> | Computed, unknown>>;

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Fields };
