import { Format } from '@rasm/format/format';
import { Array, Function, Option, Predicate, Result, String } from 'effect';
import type { Asset } from '#/model/asset';
import type { Placement } from '#/model/placement';
import type { Portfolio } from '#/model/portfolio';

// --- [CONSTANTS] -----------------------------------------------------------------------

const format = new Format({ locales: 'en' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const joinDetails = (parts: readonly (string | undefined)[]) => parts.filter(Predicate.isNotUndefined).join(' · ');
const sheetLabel = ({ number, label }: Pick<typeof Asset.Sheet.Type, 'number' | 'label'>, total: number) => joinDetails([`Sheet ${number} of ${total}`, label]);

const placementTitle = (placement: typeof Placement.Type) => joinDetails([placement.caption ?? placement.asset.name, placement.kind === 'pdf' ? sheetLabel(placement.page, placement.asset.pages.length) : undefined]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Labels = {
    confirm: (title: string, body = 'Source files stay in library. Published work changes on next publish') => ({ title, body, accept: title, reject: 'Keep', destructive: true }),
    compositionCaption: ({ items }: (typeof Portfolio.Composition)['Type']) => Option.liftPredicate(format.list(Array.filterMap(items, ({ caption }) => Result.fromNullishOr(caption, Function.constVoid))), String.isNonEmpty),
    compositionLabel: ({ items }: (typeof Portfolio.Composition)['Type']) => format.list(items.map(placementTitle)),
    descriptionLabel: ({ kind }: typeof Placement.Type) => (kind === 'video' ? 'Description or transcript' : 'Detailed description'),
    entryTitle: ({ title }: (typeof Portfolio.Entry)['Type']) => title ?? 'Untitled entry',
    format,
    joinDetails,
    literalOptions: <const T extends string>(literals: Array.NonEmptyReadonlyArray<T>) => Array.map(literals, (value) => ({ value, label: String.capitalize(value) })),
    placementAlt: (placement: typeof Placement.Type) => placement.alt ?? placementTitle(placement),
    placementTitle,
    sheetLabel,
    siteName: 'Portfolio',
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Labels };
