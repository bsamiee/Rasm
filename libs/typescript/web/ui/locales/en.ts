import type { Format } from '@rasm/format/format';

// --- [TYPES] ---------------------------------------------------------------------------

type Placed = { readonly labels: readonly string[]; readonly position: number; readonly count: number };

// --- [VALUES] --------------------------------------------------------------------------

const en = {
    problem: 'There is a problem',
    pathSeparator: ' › ',
    close: 'Close',
    skip: 'Skip to content',
    sections: 'On this page',
    carousel: 'carousel',
    slide: 'slide',
    previous: 'Previous slide',
    next: 'Next slide',
    moveUp: 'Move up',
    moveDown: 'Move down',
    moveLeft: 'Move left',
    moveRight: 'Move right',
    moveTo: 'Move to position',
    actions: 'Actions',
    previousItems: 'Previous items',
    nextItems: 'Next items',
    zoom: 'Zoom',
    zoomIn: 'Zoom in',
    zoomOut: 'Zoom out',
    zoomReset: 'Reset zoom',
    search: 'Search',
    searchPlaceholder: 'Type to search',
    filter: 'Filter',
    clearSearch: 'Clear search',
    noResults: 'No results',
    issue: ({ path, message }: { readonly path: string; readonly message: string }) => `${path} · ${message}`,
    select: ({ label }: { readonly label: string }) => `Select ${label}`,
    reorder: ({ label }: { readonly label: string }) => `Reorder ${label}`,
    position: ({ position, count }: { readonly position: number; readonly count: number }, format: Format) => `${format.number(position)} of ${format.number(count)}`,
    selected: (count: number, format: Format) => format.count(count, { other: 'selected' }),
    results: (count: number, format: Format) => format.count(count, { one: 'result', other: 'results' }),
    PickedUp: ({ labels, position, count }: Placed, format: Format) => `${format.list(labels)} picked up, position ${format.number(position)} of ${format.number(count)}. Use arrow keys to move, press again to drop, or Escape to cancel.`,
    Moved: ({ labels, position, count }: Placed, format: Format) => `${format.list(labels)} moved to position ${format.number(position)} of ${format.number(count)}.`,
    Dropped: ({ labels, position, count }: Placed, format: Format) => `${format.list(labels)} dropped at position ${format.number(position)} of ${format.number(count)}.`,
    Cancelled: ({ labels, position, count }: Placed, format: Format) => `${format.list(labels)} move canceled, position ${format.number(position)} of ${format.number(count)}.`,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { en };
