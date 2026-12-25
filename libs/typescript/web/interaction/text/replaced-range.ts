// --- [OPERATIONS] ----------------------------------------------------------------------

const longestMatch = (matches: (length: number) => boolean, minimum: number, maximum: number): number => {
    const middle = Math.ceil((minimum + maximum) / 2);
    const isMatch = matches(middle);
    return minimum === maximum ? minimum : longestMatch(matches, isMatch ? middle : minimum, isMatch ? maximum : middle - 1);
};

const replacedRange = (from: number, to: number, isSame: (start: number, shift: number, length: number) => boolean): { readonly start: number; readonly end: number; readonly until: number } => {
    const maximum = Math.min(from, to);
    const start = longestMatch((length) => isSame(0, 0, length), 0, maximum);
    const suffix = longestMatch((length) => isSame(from - length, to - from, length), 0, maximum - start);
    return { start, end: from - suffix, until: to - suffix };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { replacedRange };
