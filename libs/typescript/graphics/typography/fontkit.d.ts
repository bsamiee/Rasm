declare module 'fontkit' {
    import type { FontSource } from '#/font/source';

    export function create(buffer: FontSource['data']): unknown;
}
