// --- [OPERATIONS] ----------------------------------------------------------------------

const held = ({ altKey, ctrlKey, metaKey }: Pick<MouseEvent, 'altKey' | 'ctrlKey' | 'metaKey'>): boolean => altKey || ctrlKey || metaKey;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Shortcut = { held } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Shortcut };
