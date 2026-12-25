// --- [OPERATIONS] ----------------------------------------------------------------------

const reachable = (next: (name: string) => Iterable<string>, names: Iterable<string>, reached: ReadonlySet<string> = new Set()): ReadonlySet<string> => {
    const fresh = new Set([...names].flatMap((name) => [...next(name)])).difference(reached);
    return fresh.size === 0 ? reached : reachable(next, fresh, reached.union(fresh));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { reachable };
