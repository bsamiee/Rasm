// --- [OPERATIONS] ----------------------------------------------------------------------

const Prng = {
    lcg: (seed: number) => {
        const box = { state: seed >>> 0 };
        const nextUint32 = (): number => {
            box.state = (Math.imul(box.state, 1_664_525) + 1_013_904_223) >>> 0;
            return box.state;
        };
        return {
            nextUint32,
            nextUnit: (): number => nextUint32() / 4_294_967_296,
            nextByte: (): number => (nextUint32() >>> 24) & 0xff,
            nextInt: (min: number, max: number): number => min + (nextUint32() % Math.max(1, max - min + 1)),
        };
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Prng };
