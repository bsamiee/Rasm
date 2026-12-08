// --- [OPERATIONS] ----------------------------------------------------------------------

const holdsModifier = ({ altKey, ctrlKey, metaKey }: Pick<MouseEvent, 'altKey' | 'ctrlKey' | 'metaKey'>): boolean => altKey || ctrlKey || metaKey;

// --- [EXPORTS] -------------------------------------------------------------------------

export { holdsModifier };
