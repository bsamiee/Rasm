import { ByteSize } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const Mod = {
    manifest: '.claude-plugin/plugin.json',
    types: '.claude-plugin/types',
    hooks: 'hooks/hooks.json',
    parser: 'hooks/main.wasm',
    module: 'claude-code',
    limits: { transfer: ByteSize.mebibytes(4), compile: ByteSize.mebibytes(64) },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Mod };
