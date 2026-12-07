import { Match } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface SortableAnnouncement {
    readonly _tag: 'PickedUp' | 'Moved' | 'Dropped' | 'Cancelled';
    readonly id: string;
    readonly position: number;
    readonly count: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatReorderAnnouncement = <Item extends { readonly id: string }>(items: readonly Item[], labelOf: (item: Item) => string, announcement: SortableAnnouncement | undefined): string => {
    if (announcement === undefined) {
        return '';
    }
    const found = items.find(({ id }) => id === announcement.id);
    const label = found === undefined ? announcement.id : labelOf(found);
    return Match.value(announcement._tag).pipe(
        Match.when('PickedUp', () => `${label} picked up, position ${announcement.position} of ${announcement.count}. Use arrow keys to move, press again to drop, or Escape to cancel.`),
        Match.when('Moved', () => `${label} moved to position ${announcement.position} of ${announcement.count}.`),
        Match.when('Dropped', () => `${label} dropped at position ${announcement.position} of ${announcement.count}.`),
        Match.when('Cancelled', () => `${label} move cancelled, position ${announcement.position} of ${announcement.count}.`),
        Match.exhaustive,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { formatReorderAnnouncement };
