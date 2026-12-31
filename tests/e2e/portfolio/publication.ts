import { Array } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const PIXEL = Uint8Array.fromBase64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');

const SHEET = Uint8Array.fromBase64(
    'JVBERi0xLjQKMSAwIG9iago8PCAvVHlwZSAvQ2F0YWxvZyAvUGFnZXMgMiAwIFIgPj4KZW5kb2JqCjIgMCBvYmoKPDwgL1R5cGUgL1BhZ2VzIC9LaWRzIFszIDAgUl0gL0NvdW50IDEgPj4KZW5kb2JqCjMgMCBvYmoKPDwgL1R5cGUgL1BhZ2UgL1BhcmVudCAyIDAgUiAvTWVkaWFCb3ggWzAgMCA4NDIgNTk1XSAvUmVzb3VyY2VzIDw8IC9Gb250IDw8IC9GMSA0IDAgUiA+PiA+PiAvQ29udGVudHMgNSAwIFIgL0Fubm90cyBbNiAwIFJdID4+CmVuZG9iago0IDAgb2JqCjw8IC9UeXBlIC9Gb250IC9TdWJ0eXBlIC9UeXBlMSAvQmFzZUZvbnQgL0hlbHZldGljYSA+PgplbmRvYmoKNSAwIG9iago8PCAvTGVuZ3RoIDQ2ID4+CnN0cmVhbQpCVCAvRjEgNzIgVGYgOTYgMjYwIFRkIChIYXJib3VyIHNlY3Rpb24pIFRqIEVUCmVuZHN0cmVhbQplbmRvYmoKNiAwIG9iago8PCAvVHlwZSAvQW5ub3QgL1N1YnR5cGUgL0xpbmsgL1JlY3QgWzk2IDYwIDI5NiAxMDBdIC9Cb3JkZXIgWzAgMCAwXSAvQSA8PCAvUyAvVVJJIC9VUkkgKGh0dHBzOi8vZXhhbXBsZS5jb20vaGFyYm91cikgPj4gPj4KZW5kb2JqCnhyZWYKMCA3CjAwMDAwMDAwMDAgNjU1MzUgZiAKMDAwMDAwMDAwOSAwMDAwMCBuIAowMDAwMDAwMDU4IDAwMDAwIG4gCjAwMDAwMDAxMTUgMDAwMDAgbiAKMDAwMDAwMDI1NyAwMDAwMCBuIAowMDAwMDAwMzI3IDAwMDAwIG4gCjAwMDAwMDA0MjMgMDAwMDAgbiAKdHJhaWxlcgo8PCAvU2l6ZSA3IC9Sb290IDEgMCBSID4+CnN0YXJ0eHJlZgo1NjIKJSVFT0YK',
);

const image = (id: string, name: string, width: number, height: number) => ({ id, name, kind: 'image', mime: 'image/png', size: PIXEL.length, width, height }) as const;
const section = image('6f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f', 'harbour-section.png', 1600, 1000);
const room = image('5e0d6c1b-2a3f-4b8e-9c7d-6f5a4b3c2d1e', 'reading-room.png', 1200, 1800);
const panorama = image('8a4f2c6e-1b3d-4e5f-a7c9-0d2e4f6a8b1c', 'harbour-panorama.png', 4000, 1000);
const drawings = { id: '1d3f5b7a-9c2e-4a6b-8d0f-2b4c6e8a0c1e', kind: 'pdf', name: 'drawing-set.pdf', mime: 'application/pdf', size: SHEET.length, pages: [{ width: 842, height: 595 }] } as const;
const spare = { ...section, id: 'c3d4e5f6-a7b8-4c9d-8e0f-2a3b4c5d6e7f', name: 'spare-section.png' } as const;
const projects = { harbour: '7f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f', timber: '0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d', quay: '3c1f0e52-8a47-4d19-b6c3-2e5d7a9f1b04', tide: '9d2e4b61-5f38-4c07-a1d4-6b8c0e2f3a15' } as const;
const compositionId = (column: number, row: number) => `4c0d1e2f-5a6b-4c7d-8e9f-0000000000${column}${row}`;

const portfolio = {
    name: 'Studio Rasm',
    introduction: 'Housing, civic buildings, and studies of timber construction.',
    hero: { kind: 'image', assetId: room.id, role: 'photograph', alt: 'Reading room', framing: { mode: 'cover', x: 20, y: 80 } },
    entries: [
        {
            id: projects.harbour,
            kind: 'project',
            title: 'Harbour Library',
            compositions: [
                ...(['left', 'center', 'right'] as const).flatMap((align, column) => (['full', 'medium', 'small'] as const).map((scale, row) => ({ id: compositionId(column, row), items: [{ kind: 'image', assetId: panorama.id, role: 'drawing' }], scale, align }))),
                {
                    id: compositionId(3, 0),
                    items: [
                        { kind: 'image', assetId: section.id, role: 'drawing' },
                        { kind: 'image', assetId: room.id, role: 'photograph', framing: { mode: 'contain' } },
                    ],
                },
            ],
        },
        { id: projects.timber, kind: 'study', title: 'Timber Joints' },
        { id: projects.quay, kind: 'project', title: 'Quay Pavilion', compositions: [{ id: compositionId(4, 0), items: [{ kind: 'pdf', assetId: drawings.id, page: 1 }] }] },
        { id: projects.tide, kind: 'project', title: 'Tide Archive', cover: { kind: 'image', assetId: section.id, role: 'drawing' } },
    ],
} as const;

const publication = {
    portfolio,
    projects,
    library: { section: { asset: section, bytes: PIXEL }, room: { asset: room, bytes: PIXEL }, panorama: { asset: panorama, bytes: PIXEL }, drawings: { asset: drawings, bytes: SHEET }, spare: { asset: spare, bytes: PIXEL } },
    composition: (position: number) => Array.getUnsafe(portfolio.entries[0].compositions, position - 1).id,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { publication };
