import { Record } from 'effect';
import { tgpu } from 'typegpu';
import { Site } from '#/shaders/site.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Records = {
    of: <const Each extends Readonly<globalThis.Record<string, number | readonly [number, number]>>>(each: Each) => ({
        each,
        read: tgpu.comptime((key: keyof Each & string) => {
            const column = Record.keys(each).indexOf(key);
            return (index: number) => {
                'use gpu';
                return Site.record(index, column);
            };
        }),
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Records };
