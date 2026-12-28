import { Record } from 'effect';
import { tgpu } from 'typegpu';
import { ShaderInputs } from '#/shaders/inputs.gpu';
import type { Stage } from '#/shaders/stage.gpu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const records = <const Each extends Parameters<typeof Stage.uniforms>[0]>(defaults: Each) => {
    const columns = Record.keys(defaults);
    return {
        defaults,
        read: tgpu.comptime((key: keyof Each & string) => {
            const column = columns.indexOf(key);
            return (index: number) => {
                'use gpu';
                return ShaderInputs.record(index, column);
            };
        }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { records };
