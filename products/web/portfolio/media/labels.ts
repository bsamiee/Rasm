import { Format } from '@rasm/format/format';
import { Array, Function, Option, Predicate, Result, String } from 'effect';
import type { Sheet } from '#/model/asset';
import type { Composition } from '#/model/placement';
import type { Entry } from '#/model/portfolio';

// --- [CONSTANTS] -----------------------------------------------------------------------

const format = new Format({ locales: 'en' });
const confirmation = {
    cancelLabel: 'Keep',
    description: 'Source files stay in library. Published work changes on next publish',
    triggerClass: 'button button-ghost',
    backdropClass: 'modal-backdrop',
    viewportClass: 'modal-viewport',
    popupClass: 'confirm-dialog',
    actionsClass: 'confirm-actions',
    cancelClass: 'button button-outline',
    confirmClass: 'button',
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const literalOptions = <const T extends string>(literals: readonly T[]) => literals.map((id) => ({ id, label: String.capitalize(id) }));
const joinDetails = (parts: readonly (string | undefined)[]) => parts.filter(Predicate.isNotUndefined).join(' · ');
const sheetLabel = ({ number, label }: Pick<Sheet, 'number' | 'label'>, total: number) => joinDetails([`Sheet ${number} of ${total}`, label]);
const entryTitle = ({ title }: Entry) => title ?? 'Untitled entry';
const placementTitle = (placement: Composition['items'][number]) => joinDetails([placement.caption ?? placement.asset.name, placement.kind === 'pdf' ? sheetLabel(placement.page, placement.asset.pages.length) : undefined]);
const placementAlt = (placement: Composition['items'][number]) => placement.alt ?? placementTitle(placement);
const descriptionLabel = ({ kind }: Composition['items'][number]) => (kind === 'video' ? 'Description or transcript' : 'Detailed description');
const compositionLabel = ({ items }: Composition) => format.list(items.map(placementTitle));
const compositionCaption = ({ items }: Composition) => Option.liftPredicate(format.list(Array.filterMap(items, ({ caption }) => Result.fromNullishOr(caption, Function.constVoid))), String.isNonEmpty);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Labels = {
    confirmation,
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
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Labels };
