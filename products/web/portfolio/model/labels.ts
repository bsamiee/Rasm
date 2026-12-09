import { Format } from '@rasm/format/format';
import { Array, Function, Option, Predicate, Result, String } from 'effect';
import type { Asset } from '#/model/asset';
import type { Placement } from '#/model/placement';
import type { Portfolio } from '#/model/portfolio';

// --- [CONSTANTS] -----------------------------------------------------------------------

const format = new Format({ locales: 'en' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const confirm = (title: string, body = 'Source files stay in library. Published work changes on next publish') => ({ title, body, accept: title, reject: 'Keep', destructive: true });
const literalOptions = <const T extends string>(literals: Array.NonEmptyReadonlyArray<T>) => Array.map(literals, (value) => ({ value, label: String.capitalize(value) }));
const joinDetails = (parts: readonly (string | undefined)[]) => parts.filter(Predicate.isNotUndefined).join(' · ');
const sheetLabel = ({ number, label }: Pick<typeof Asset.Sheet.Type, 'number' | 'label'>, total: number) => joinDetails([`Sheet ${number} of ${total}`, label]);
const entryTitle = ({ title }: (typeof Portfolio.Entry)['Type']) => title ?? 'Untitled entry';
const placementTitle = (placement: typeof Placement.Type) => joinDetails([placement.caption ?? placement.asset.name, placement.kind === 'pdf' ? sheetLabel(placement.page, placement.asset.pages.length) : undefined]);
const placementAlt = (placement: typeof Placement.Type) => placement.alt ?? placementTitle(placement);
const descriptionLabel = ({ kind }: typeof Placement.Type) => (kind === 'video' ? 'Description or transcript' : 'Detailed description');
const compositionLabel = ({ items }: (typeof Portfolio.Composition)['Type']) => format.list(items.map(placementTitle));
const compositionCaption = ({ items }: (typeof Portfolio.Composition)['Type']) => Option.liftPredicate(format.list(Array.filterMap(items, ({ caption }) => Result.fromNullishOr(caption, Function.constVoid))), String.isNonEmpty);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Labels = {
    confirm,
    compositionCaption,
    compositionLabel,
    descriptionLabel,
    entryTitle,
    format,
    joinDetails,
    literalOptions,
    placementAlt,
    placementTitle,
    sheetLabel,
    siteName: 'Portfolio',
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Labels };
