import type { FontSource } from '#/font/source';

declare module 'fontkit' {
    export function create(buffer: FontSource['data'], postscriptName?: string): unknown;
}
