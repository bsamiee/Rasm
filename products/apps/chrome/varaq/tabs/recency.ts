import type { Option } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Card {
    readonly tab: chrome.tabs.Tab & { readonly id: number };
    readonly group: Option.Option<chrome.tabGroups.TabGroup>;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Card };
