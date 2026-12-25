import { Record } from 'effect';
import { tgpu } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Records = {
    of: <const Each extends Readonly<globalThis.Record<string, number | readonly [number, number]>>>(defaults: Each) => ({
        defaults,
        read: tgpu.comptime((key: keyof Each & string) => {
            const column = Record.keys(defaults).indexOf(key);
            return (index: number) => {
                'use gpu';
                return ShaderInputs.record(index, column);
            };
        }),
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Records };
