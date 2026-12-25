// --- [OPERATIONS] ----------------------------------------------------------------------

const isCompositionKey = ({ isComposing, timeStamp }: KeyboardEvent, ended: number): boolean => isComposing || timeStamp <= ended;

// --- [EXPORTS] -------------------------------------------------------------------------

export { isCompositionKey };
