// --- [COMPOSITION] ---------------------------------------------------------------------

const Shortcut = { held: ({ altKey, ctrlKey, metaKey }: Pick<MouseEvent, 'altKey' | 'ctrlKey' | 'metaKey'>): boolean => altKey || ctrlKey || metaKey } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shortcut };
