declare module 'fontkit/core' {
    export function create(buffer: Uint8Array): unknown;
    export function registerFormat(format: unknown): void;
}
declare module 'fontkit/formats/TTFFont' {
    export const TTFFont: unknown;
}
declare module 'fontkit/formats/TrueTypeCollection' {
    export const TrueTypeCollection: unknown;
}
declare module 'fontkit/formats/DFont' {
    export const DFont: unknown;
}
