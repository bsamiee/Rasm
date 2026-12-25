import { Rendition } from '@rasm/web-media/rendition';
import { expect, it } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

it('offers the newest format first, a format of no encoder last, and each width in the order given', () => {
    const inputs = [
        { mime: 'image/gif', width: 800, src: '/original.gif' },
        { mime: 'image/png', width: 400, src: '/small.png' },
        { mime: 'image/webp', width: 400, src: '/small.webp' },
        { mime: 'image/jpeg', width: 800, src: '/large.jpg' },
        { mime: 'image/jxl', width: 800, src: '/large.jxl' },
        { mime: 'image/avif', width: 800, src: '/large.avif' },
        { mime: 'image/webp', width: 800, src: '/large.webp' },
    ] as const;

    expect(Rendition.sources(inputs).map(({ mime, renditions }) => [mime, Rendition.srcset(renditions, ({ src }) => src)])).toStrictEqual([
        ['image/jxl', '/large.jxl 800w'],
        ['image/avif', '/large.avif 800w'],
        ['image/webp', '/small.webp 400w, /large.webp 800w'],
        ['image/jpeg', '/large.jpg 800w'],
        ['image/png', '/small.png 400w'],
        ['image/gif', '/original.gif 800w'],
    ]);
});
