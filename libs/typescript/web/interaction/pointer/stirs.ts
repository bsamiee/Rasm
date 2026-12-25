// --- [OPERATIONS] ----------------------------------------------------------------------

const stirs = (last: PointerEvent | undefined, { clientX, clientY }: PointerEvent): boolean => last !== undefined && (last.clientX !== clientX || last.clientY !== clientY);

// --- [EXPORTS] -------------------------------------------------------------------------

export { stirs };
