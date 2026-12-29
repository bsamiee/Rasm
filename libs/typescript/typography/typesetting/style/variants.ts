// --- [VALUES] --------------------------------------------------------------------------

const VARIANTS = {
    keywords: { caps: { normal: {}, 'small-caps': { smcp: 1 }, 'all-small-caps': { c2sc: 1, smcp: 1 }, 'petite-caps': { pcap: 1 }, 'all-petite-caps': { c2pc: 1, pcap: 1 }, unicase: { unic: 1 }, 'titling-caps': { titl: 1 } }, position: { normal: {}, sub: { subs: 1 }, super: { sups: 1 } } },
    numeric: {
        figures: { normal: {}, 'lining-nums': { lnum: 1 }, 'oldstyle-nums': { onum: 1 } },
        spacing: { normal: {}, 'proportional-nums': { pnum: 1 }, 'tabular-nums': { tnum: 1 } },
        fractions: { normal: {}, 'diagonal-fractions': { frac: 1 }, 'stacked-fractions': { afrc: 1 } },
        ordinal: { normal: {}, ordinal: { ordn: 1 } },
        zero: { normal: {}, 'slashed-zero': { zero: 1 } },
    },
    eastAsian: { variant: { normal: {}, jis78: { jp78: 1 }, jis83: { jp83: 1 }, jis90: { jp90: 1 }, jis04: { jp04: 1 }, simplified: { smpl: 1 }, traditional: { trad: 1 } }, width: { normal: {}, 'full-width': { fwid: 1 }, 'proportional-width': { pwid: 1 } }, ruby: { normal: {}, ruby: { ruby: 1 } } },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { VARIANTS };
