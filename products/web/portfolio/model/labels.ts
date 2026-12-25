import { Format } from '@rasm/intl/format';
import { Array, Predicate, String } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Labels = {
    confirm: (title: string, body = 'Source files stay in library. Published work changes on next publish') => ({ title, body, accept: title, reject: 'Keep', destructive: true }),
    format: new Format({ locales: 'en' }),
    joinDetails: (parts: readonly (string | undefined)[]) => parts.filter(Predicate.isNotUndefined).join(' · '),
    literalOptions: <const T extends string>(literals: Array.NonEmptyReadonlyArray<T>) => Array.map(literals, (value) => ({ value, label: String.capitalize(value) })),
    siteName: 'Portfolio',
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Labels };
