// --- [OPERATIONS] ----------------------------------------------------------------------

const lowerBound = (count: number, isBefore: (index: number) => boolean, from = 0): number => {
    const middle = Math.floor((from + count) / 2);
    const advance = from < count && isBefore(middle);
    return from >= count ? from : lowerBound(advance ? count : middle, isBefore, advance ? middle + 1 : from);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { lowerBound };
