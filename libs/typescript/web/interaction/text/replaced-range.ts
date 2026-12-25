// --- [OPERATIONS] ----------------------------------------------------------------------

const longest = (holds: (length: number) => boolean, known: number, most: number): number => {
    const middle = Math.ceil((known + most) / 2);
    const reaches = holds(middle);
    return known === most ? known : longest(holds, reaches ? middle : known, reaches ? most : middle - 1);
};

const replacedRange = (from: number, to: number, same: (start: number, shift: number, length: number) => boolean): { readonly start: number; readonly end: number; readonly until: number } => {
    const most = Math.min(from, to);
    const start = longest((length) => same(0, 0, length), 0, most);
    const rest = longest((length) => same(from - length, to - from, length), 0, most - start);
    return { start, end: from - rest, until: to - rest };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { replacedRange };
