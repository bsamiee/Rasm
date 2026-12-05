import { Array } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const rewriteText = (text: string, rewrite: (character: string, start: number) => string) => {
    const [{ target: end }, pieces] = Array.mapAccum(text, { source: 0, target: 0 }, ({ source, target }, character) => {
        const value = rewrite(character, source);
        const offsets = Array.makeBy(character.length, (unit) => target + Math.min(unit, Math.max(0, value.length - 1)));
        return [
            { source: source + character.length, target: target + value.length },
            { value, offsets },
        ] as const;
    });
    const offsets = [...pieces.flatMap((piece) => piece.offsets), end];
    return { text: pieces.map(({ value }) => value).join(''), offsets, offset: (at: number) => offsets[at] ?? at };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { rewriteText };
