// --- [FIXTURES] ------------------------------------------------------------------------

const bars = <const Options extends { readonly scale?: 'linear' | 'logarithmic'; readonly limits?: readonly [number, number]; readonly grouped?: boolean }>(values: Readonly<Record<string, readonly number[]>>, options?: Options) => ({
    rows: Object.entries(values).flatMap(([city, years]) => years.map((value, index) => ({ city, year: `${2024 + index}`, value }))),
    scale: 'linear' as const,
    grouped: false,
    ...options,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { bars };
