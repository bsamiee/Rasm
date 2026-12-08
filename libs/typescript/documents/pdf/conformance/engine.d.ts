declare module 'kura-pdf-wasm/engine/kura.js' {
    export default function createModule(): Promise<{ convert(input: Uint8Array, level: string, options: object): unknown }>;
}
