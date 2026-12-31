import type { Buffer } from 'node:buffer';
import { readFileSync } from 'node:fs';
import { layer } from '@effect/vitest';
import { FontLoader } from '@rasm/typesetting/font/loader';
import type { Effect } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const files = new Map<string, Buffer<ArrayBuffer>>();

// --- [TYPES] ---------------------------------------------------------------------------

type OpenFace = ReturnType<FontLoader['Service']['open']>;

// --- [FIXTURES] ------------------------------------------------------------------------

const read = (url: string) => files.getOrInsertComputed(url, (address) => readFileSync(new URL(address)));

const fonts = {
    get suite() {
        return layer(FontLoader.layer, { excludeTestServices: true });
    },
    open: (...args: Parameters<FontLoader['Service']['open']>): Effect.Effect<Effect.Success<OpenFace>, Effect.Error<OpenFace>, FontLoader> => FontLoader.use((loader) => loader.open(...args)),
    get inter() {
        return read(import.meta.resolve('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2'));
    },
    get googleSansFlex() {
        return read(import.meta.resolve('@fontsource-variable/google-sans-flex/files/google-sans-flex-latin-full-normal.woff2'));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { fonts };
