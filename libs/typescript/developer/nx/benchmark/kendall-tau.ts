import { Array, Number } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const kendallTau = (pairs: readonly (readonly [proxy: number, canonical: number])[], options?: { readonly minDeltaProxy?: number; readonly minDeltaCanonical?: number }) => {
    const minProxy = globalThis.Number.isFinite(options?.minDeltaProxy ?? 0) ? Number.max(0, options?.minDeltaProxy ?? 0) : 0;
    const minCanonical = globalThis.Number.isFinite(options?.minDeltaCanonical ?? 0) ? Number.max(0, options?.minDeltaCanonical ?? 0) : 0;
    const finite = pairs.filter(([px, cx]) => globalThis.Number.isFinite(px) && globalThis.Number.isFinite(cx));
    const counts = Array.reduce(
        finite.flatMap(([px, cx], i) => finite.slice(i + 1).map(([py, cy]) => [px - py, cx - cy] as const)),
        { concordant: 0, discordant: 0, tiesProxy: 0, tiesCanonical: 0, pairs: 0 },
        (acc, [dx, dy]) => {
            const tiedX = Math.abs(dx) < minProxy;
            const tiedY = Math.abs(dy) < minCanonical;
            const sx = tiedX ? 0 : Math.sign(dx);
            const sy = tiedY ? 0 : Math.sign(dy);
            return tiedX && tiedY
                ? acc
                : {
                      concordant: acc.concordant + (sx * sy > 0 ? 1 : 0),
                      discordant: acc.discordant + (sx * sy < 0 ? 1 : 0),
                      tiesProxy: acc.tiesProxy + (sx === 0 ? 1 : 0),
                      tiesCanonical: acc.tiesCanonical + (sy === 0 ? 1 : 0),
                      pairs: acc.pairs + 1,
                  };
        },
    );
    const denom = Math.sqrt((counts.pairs - counts.tiesProxy) * (counts.pairs - counts.tiesCanonical));
    return { ...counts, tau: denom > 0 ? Number.clamp((counts.concordant - counts.discordant) / denom, { minimum: -1, maximum: 1 }) : 0 };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { kendallTau };
