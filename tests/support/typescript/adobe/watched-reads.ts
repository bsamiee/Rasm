import { Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const watchedReads = <T extends object>(target: T, fields: Record.ReadonlyRecord<string, unknown>, read: (field: string) => void): T =>
    Object.defineProperties(
        target,
        Record.map(fields, (value, field) => ({
            enumerable: true,
            get: () => {
                read(field);
                return value;
            },
        })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { watchedReads };
