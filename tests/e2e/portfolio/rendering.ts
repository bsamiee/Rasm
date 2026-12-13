import type { Page } from '@playwright/test';
import { Record } from 'effect';
import type { Published } from '#/served';

// --- [TYPES] ---------------------------------------------------------------------------

interface Rendering {
    readonly viewer: keyof typeof drawn;
    readonly path: string;
    readonly shows: string;
    readonly width: number;
    readonly act?: (page: Page) => Promise<void>;
    readonly read: () => unknown;
    readonly expected: unknown;
    readonly gecko?: true;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PIXEL = Uint8Array.fromBase64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');
const SHEET = Uint8Array.fromBase64(
    'JVBERi0xLjQKMSAwIG9iago8PCAvVHlwZSAvQ2F0YWxvZyAvUGFnZXMgMiAwIFIgPj4KZW5kb2JqCjIgMCBvYmoKPDwgL1R5cGUgL1BhZ2VzIC9LaWRzIFszIDAgUl0gL0NvdW50IDEgPj4KZW5kb2JqCjMgMCBvYmoKPDwgL1R5cGUgL1BhZ2UgL1BhcmVudCAyIDAgUiAvTWVkaWFCb3ggWzAgMCA4NDIgNTk1XSAvUmVzb3VyY2VzIDw8IC9Gb250IDw8IC9GMSA0IDAgUiA+PiA+PiAvQ29udGVudHMgNSAwIFIgPj4KZW5kb2JqCjQgMCBvYmoKPDwgL1R5cGUgL0ZvbnQgL1N1YnR5cGUgL1R5cGUxIC9CYXNlRm9udCAvSGVsdmV0aWNhID4+CmVuZG9iago1IDAgb2JqCjw8IC9MZW5ndGggNDYgPj4Kc3RyZWFtCkJUIC9GMSA3MiBUZiA5NiAyNjAgVGQgKEhhcmJvdXIgc2VjdGlvbikgVGogRVQKZW5kc3RyZWFtCmVuZG9iagp4cmVmCjAgNgowMDAwMDAwMDAwIDY1NTM1IGYgCjAwMDAwMDAwMDkgMDAwMDAgbiAKMDAwMDAwMDA1OCAwMDAwMCBuIAowMDAwMDAwMTE1IDAwMDAwIG4gCjAwMDAwMDAyNDEgMDAwMDAgbiAKMDAwMDAwMDMxMSAwMDAwMCBuIAp0cmFpbGVyCjw8IC9TaXplIDYgL1Jvb3QgMSAwIFIgPj4Kc3RhcnR4cmVmCjQwNwolJUVPRgo=',
);
const DESKTOP = 1280;
const PHONE = 390;
const section = { id: '6f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f', kind: 'image', name: 'harbour-section.png', mime: 'image/png', size: PIXEL.length, width: 1600, height: 1000 } as const;
const room = { id: '5e0d6c1b-2a3f-4b8e-9c7d-6f5a4b3c2d1e', kind: 'image', name: 'reading-room.png', mime: 'image/png', size: PIXEL.length, width: 1200, height: 1800 } as const;
const panorama = { id: '8a4f2c6e-1b3d-4e5f-a7c9-0d2e4f6a8b1c', kind: 'image', name: 'harbour-panorama.png', mime: 'image/png', size: PIXEL.length, width: 4000, height: 1000 } as const;
const drawings = { id: '1d3f5b7a-9c2e-4a6b-8d0f-2b4c6e8a0c1e', kind: 'pdf', name: 'drawing-set.pdf', mime: 'application/pdf', size: SHEET.length, pages: [{ width: 842, height: 595 }] } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const indexes = () => {
    const title = document.querySelector('h1')?.getBoundingClientRect();
    const shown = [...document.querySelectorAll('nav[aria-label="Work index"] :is(nav, select)')].filter((control) => control.checkVisibility());
    return {
        forms: shown.map((control) => (control instanceof HTMLSelectElement ? 'select' : 'links')),
        clear: shown.map((control) => control.getBoundingClientRect()).every(({ left, right, top, bottom }) => title !== undefined && (right <= title.left || left >= title.right || bottom <= title.top || top >= title.bottom)),
    };
};

const paired = () => {
    const composition = document.querySelector('[aria-label="Harbour Library compositions"] [data-carousel-slide]:has(figure + figure)');
    const [first, second] = Array.from(composition?.querySelectorAll('figure > :first-child') ?? [], (frame) => frame.getBoundingClientRect());
    return composition === null || first === undefined || second === undefined ? null : { beside: second.left >= first.right, beneath: second.top >= first.bottom };
};

const expanded = () => {
    const viewer = document.querySelector('[role="dialog"]');
    const frame = viewer?.getBoundingClientRect();
    const stage = viewer?.querySelector('.viewer-stage')?.getBoundingClientRect();
    const margins = frame === undefined ? [] : [frame.top, frame.left, document.documentElement.clientWidth - frame.right, document.documentElement.clientHeight - frame.bottom].map(Math.round);
    return viewer === null || frame === undefined || stage === undefined
        ? null
        : {
              bleeds: margins.every((margin) => margin === 0),
              front: document.elementFromPoint(stage.left + stage.width / 2, stage.top + stage.height / 2)?.closest('[role="dialog"]') === viewer,
              focused: viewer.contains(document.activeElement),
          };
};

const docked = () => {
    const editor = document.querySelector('[role="dialog"]')?.getBoundingClientRect();
    return editor === undefined ? null : { edges: [document.documentElement.clientWidth - editor.right, editor.top, document.documentElement.clientHeight - editor.bottom].map((gap) => Math.abs(Math.round(gap))), beside: Math.round(editor.left) > 0 };
};

const sequenced = () => {
    const editor = document.querySelector('[role="dialog"]');
    const list = editor?.querySelector('[role="list"][aria-label="Harbour Library compositions"]');
    const composing = editor?.querySelector('.composition-editor');
    const toggle = editor?.querySelector('[aria-label="Choose composition"]');
    return list === null || list === undefined || composing === null || composing === undefined || toggle === null || toggle === undefined
        ? null
        : { list: list.checkVisibility(), toggle: toggle.checkVisibility(), beside: list.checkVisibility() && composing.getBoundingClientRect().left >= list.getBoundingClientRect().right };
};

const carouselPosition = () => {
    const carousel = document.querySelector('[aria-label="Harbour Library compositions"]');
    const viewport = carousel?.querySelector('[data-carousel-viewport]');
    const box = viewport?.getBoundingClientRect();
    const middle = box === undefined ? null : document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2);
    return box === undefined
        ? null
        : {
              selected: carousel?.querySelector('[data-carousel-slide]:not([inert])')?.getAttribute('aria-label') ?? null,
              within: [...(carousel?.querySelectorAll('[data-carousel-slide]') ?? [])].flatMap((slide) => {
                  const { left, right } = slide.getBoundingClientRect();
                  return right > box.left + 1 && left < box.right - 1 ? [slide.getAttribute('aria-label')] : [];
              }),
              centre: middle?.closest('[data-carousel-slide]')?.getAttribute('aria-label') ?? null,
              spill: document.documentElement.scrollWidth - document.documentElement.clientWidth,
          };
};

const editorDialog = (page: Page) => page.getByRole('dialog', { name: 'Portfolio editor' });
const carousel = (page: Page) => page.getByRole('region', { name: 'Harbour Library compositions' });
const documentRegion = (page: Page) => page.getByRole('region', { name: 'Document' });

const revealCarousel = (page: Page) =>
    carousel(page)
        .locator('[data-carousel-viewport]')
        .evaluate((viewport) => viewport.scrollIntoView({ block: 'center', behavior: 'instant' }));
const openRoom = (page: Page) =>
    page
        .getByRole('figure')
        .filter({ has: page.getByRole('img', { name: 'Reading room', exact: true }) })
        .getByRole('button', { name: 'Expand reading-room.png' })
        .click();
const openSheet = async (page: Page) => {
    await page.getByRole('button', { name: 'Expand drawing-set.pdf · Sheet 1 of 1' }).click();
    await documentRegion(page).getByText('Harbour section', { exact: true }).waitFor({ state: 'visible' });
};
const openSequence = (page: Page) =>
    editorDialog(page)
        .getByRole('list', { name: 'Projects and studies' })
        .getByRole('button', { name: /^Harbour Library/u })
        .click();
const openFiles = (page: Page) => editorDialog(page).getByRole('tab', { name: 'Files' }).click();

// --- [COMPOSITION] ---------------------------------------------------------------------

const drawn = {
    visitor: {
        path: '/',
        rows: [
            { shows: 'shows the side index as the one Work index at desktop width, clear of the page title', width: DESKTOP, read: indexes, expected: { forms: ['links'], clear: true } },
            { shows: 'shows the select as the one Work index at phone width', width: PHONE, read: indexes, expected: { forms: ['select'], clear: true }, gecko: true },
            {
                shows: 'sizes the cover of an entry below the fold to the 1600 by 1000 of its drawing before its image is in the page',
                width: DESKTOP,
                read: () => {
                    const chapter = [...document.querySelectorAll('h3')].find(({ textContent }) => textContent === 'Tide Archive');
                    const figure = chapter?.closest('section')?.querySelector('figure');
                    const box = figure?.getBoundingClientRect();
                    return box === undefined ? null : { ratio: (box.width / box.height).toFixed(1), image: figure?.querySelector('img') !== null };
                },
                expected: { ratio: '1.6', image: false },
                gecko: true,
            },
            {
                shows: 'frames the hero photograph around its focus point of 20 across and 80 down',
                width: DESKTOP,
                read: () => {
                    const photograph = document.querySelector('img[alt="Reading room"]');
                    return photograph === null ? null : getComputedStyle(photograph).objectPosition;
                },
                expected: '20% 80%',
            },
            {
                shows: 'serves one title and one description from the published profile with every published entry',
                width: DESKTOP,
                read: () => ({
                    titles: Array.from(document.querySelectorAll('title'), ({ textContent }) => textContent),
                    descriptions: Array.from(document.querySelectorAll('meta[name="description"]'), (described) => described.getAttribute('content')),
                    work: Array.from(document.querySelectorAll('h3'), ({ textContent }) => textContent),
                }),
                expected: { titles: ['Studio Rasm · Architecture'], descriptions: ['Housing, civic buildings, and studies of timber construction.'], work: ['Harbour Library', 'Timber Joints', 'Quay Pavilion', 'Tide Archive'] },
            },
            {
                shows: 'hydrates the streamed document under its one title, an entry picked from the side index becoming the current work and taking focus',
                width: DESKTOP,
                act: (page: Page) => page.getByRole('navigation', { name: 'Work index' }).getByRole('link', { name: 'Timber Joints' }).click(),
                read: () => ({
                    current: Array.from(document.querySelectorAll('[aria-current="location"]'), ({ textContent }) => textContent),
                    focused: document.activeElement instanceof HTMLHeadingElement ? document.activeElement.textContent : null,
                    titles: Array.from(document.querySelectorAll('title'), ({ textContent }) => textContent),
                }),
                expected: { current: ['Timber Joints'], focused: 'Timber Joints', titles: ['Studio Rasm · Architecture'] },
                gecko: true,
            },
            {
                shows: 'fills its container at full scale and puts a narrower composition at the left edge, the middle, or the right edge its alignment names',
                width: DESKTOP,
                read: () =>
                    [...document.querySelectorAll<HTMLElement>('[aria-label="Harbour Library compositions"] [data-carousel-slide] > [data-scale][data-align]')].slice(0, 9).map((composition) => {
                        const frame = composition.getBoundingClientRect();
                        const items = composition.firstElementChild?.getBoundingClientRect() ?? frame;
                        const free = frame.width - items.width;
                        return [`${composition.dataset['scale']} ${composition.dataset['align']}`, Math.round(free) === 0 ? 'fills' : Math.abs(Math.round(((items.left - frame.left) / free) * 100))];
                    }),
                expected: [
                    ['full left', 'fills'],
                    ['medium left', 0],
                    ['small left', 0],
                    ['full center', 'fills'],
                    ['medium center', 50],
                    ['small center', 50],
                    ['full right', 'fills'],
                    ['medium right', 100],
                    ['small right', 100],
                ],
            },
            {
                shows: 'draws small narrower than medium and medium narrower than full at every alignment',
                width: DESKTOP,
                read: () => {
                    const measured = [...document.querySelectorAll<HTMLElement>('[aria-label="Harbour Library compositions"] [data-carousel-slide] > [data-scale][data-align]')]
                        .slice(0, 9)
                        .map((composition) => ({ scale: composition.dataset['scale'], align: composition.dataset['align'], width: composition.firstElementChild?.getBoundingClientRect().width ?? 0 }));
                    const narrowing = measured.toSorted((narrow, wide) => narrow.width - wide.width);
                    const along = (edge: string) => narrowing.flatMap(({ align, scale }) => (align === edge ? [scale] : []));
                    return { left: along('left'), center: along('center'), right: along('right') };
                },
                expected: { left: ['small', 'medium', 'full'], center: ['small', 'medium', 'full'], right: ['small', 'medium', 'full'] },
            },
            { shows: 'sets the two items of a composition side by side at desktop width', width: DESKTOP, read: paired, expected: { beside: true, beneath: false } },
            { shows: 'stacks the two items of a composition at phone width', width: PHONE, read: paired, expected: { beside: false, beneath: true } },
            {
                shows: 'gives two items side by side one height, each frame in the shape of its file, 1600 by 1000 and 1200 by 1800',
                width: DESKTOP,
                read: () => {
                    const [first, second] = Array.from(document.querySelectorAll('[aria-label="Harbour Library compositions"] [data-carousel-slide]:has(figure + figure) figure > :first-child'), (frame) => frame.getBoundingClientRect());
                    return first === undefined || second === undefined ? null : { taller: Math.abs(Math.round(first.height - second.height)), shapes: [first, second].map(({ width, height }) => (width / height).toFixed(1)) };
                },
                expected: { taller: 0, shapes: ['1.6', '0.7'] },
                gecko: true,
            },
            {
                shows: 'shows only the first of ten compositions in its carousel, under the pointer at its middle, the rest clipped inside the page width',
                width: DESKTOP,
                act: revealCarousel,
                read: carouselPosition,
                expected: { selected: '1 of 10', within: ['1 of 10'], centre: '1 of 10', spill: 0 },
                gecko: true,
            },
            {
                shows: 'shows only the second composition once Next slide is pressed, the rest clipped inside the page width',
                width: DESKTOP,
                act: async (page: Page) => {
                    await carousel(page).getByRole('button', { name: 'Next slide' }).click();
                    await revealCarousel(page);
                },
                read: carouselPosition,
                expected: { selected: '2 of 10', within: ['2 of 10'], centre: '2 of 10', spill: 0 },
                gecko: true,
            },
            { shows: 'opens the viewer in front of the page with a margin and focus inside it at desktop width', width: DESKTOP, act: openRoom, read: expanded, expected: { bleeds: false, front: true, focused: true }, gecko: true },
            { shows: 'opens the viewer over the whole page with focus inside it at phone width', width: PHONE, act: openRoom, read: expanded, expected: { bleeds: true, front: true, focused: true } },
            {
                shows: 'opens the contact sheet, which scrolls to its last composition while Close stays in reach and focus stays in the list',
                width: DESKTOP,
                act: async (page: Page) => {
                    await carousel(page).getByRole('button', { name: 'Overview' }).click();
                    const list = page.getByRole('listbox', { name: 'Compositions in Harbour Library' });
                    await list.waitFor({ state: 'visible' });
                    await list.evaluate((element) => element.scrollTo({ top: element.scrollHeight, behavior: 'instant' }));
                },
                read: () => {
                    const list = document.querySelector('[role="listbox"][aria-label="Compositions in Harbour Library"]');
                    const modal = list?.closest('[role="dialog"]');
                    const last = [...(list?.querySelectorAll('[role="option"]') ?? [])].at(-1);
                    const close = [...(modal?.querySelectorAll('button') ?? [])].find(({ textContent }) => textContent === 'Close')?.getBoundingClientRect();
                    const reached = close === undefined ? null : document.elementFromPoint(close.left + close.width / 2, close.top + close.height / 2);
                    return list === null || close === undefined
                        ? null
                        : {
                              scrolled: list.scrollTop > 0,
                              last: last?.getAttribute('aria-label') ?? null,
                              close: reached?.closest('button')?.textContent ?? null,
                              focused: list.contains(document.activeElement),
                          };
                },
                expected: { scrolled: true, last: 'Composition 10', close: 'Close', focused: true },
            },
            {
                shows: 'fits a sheet in the viewer stage with its text under the pointer and nothing to scroll',
                width: DESKTOP,
                act: openSheet,
                read: () => {
                    const scroller = document.querySelector('[role="region"][aria-label="Document"]');
                    const text = scroller?.querySelector('.textLayer span')?.getBoundingClientRect();
                    return scroller === null || text === undefined
                        ? null
                        : {
                              overflow: [scroller.scrollWidth - scroller.clientWidth, scroller.scrollHeight - scroller.clientHeight],
                              under: document.elementFromPoint(text.left + text.width / 2, text.top + text.height / 2)?.textContent ?? null,
                          };
                },
                expected: { overflow: [0, 0], under: 'Harbour section' },
                gecko: true,
            },
            {
                shows: 'scrolls a zoomed sheet inside the viewer stage to 40 across and 30 down',
                width: DESKTOP,
                act: async (page: Page) => {
                    await openSheet(page);
                    const zoom = page.getByRole('dialog').getByRole('button', { name: 'Zoom in' });
                    await zoom.click();
                    await zoom.click();
                    await zoom.click();
                    await page.waitForFunction(() => {
                        const region = document.querySelector('[role="region"][aria-label="Document"]');
                        return region !== null && region.scrollWidth - region.clientWidth >= 40 && region.scrollHeight - region.clientHeight >= 30;
                    });
                    await documentRegion(page).evaluate((region) => region.scrollTo({ left: 40, top: 30, behavior: 'instant' }));
                },
                read: () => {
                    const scroller = document.querySelector('[role="region"][aria-label="Document"]');
                    return scroller === null ? null : [scroller.scrollLeft, scroller.scrollTop].map(Math.round);
                },
                expected: [40, 30],
                gecko: true,
            },
            {
                shows: 'passes a pointer over sheet text to the page under it with Pan on, and takes touch drags itself',
                width: DESKTOP,
                act: async (page: Page) => {
                    await openSheet(page);
                    await page.getByRole('dialog').getByRole('button', { name: 'Pan' }).click();
                },
                read: () => {
                    const scroller = document.querySelector('[role="region"][aria-label="Document"]');
                    const pan = document.querySelector('[role="dialog"] [role="toolbar"] button[aria-label="Pan"]');
                    const text = scroller?.querySelector('.textLayer span')?.getBoundingClientRect();
                    return scroller === null || text === undefined ? null : { pans: pan?.getAttribute('aria-pressed') === 'true', touch: getComputedStyle(scroller).touchAction, text: document.elementFromPoint(text.left + text.width / 2, text.top + text.height / 2)?.closest('.textLayer') !== null };
                },
                expected: { pans: true, touch: 'none', text: false },
                gecko: true,
            },
        ],
    },
    owner: {
        path: '/?edit=true',
        rows: [
            { shows: 'docks the editor at the end of the page from top to bottom, the page in view beside it at desktop width', width: DESKTOP, read: docked, expected: { edges: [0, 0, 0], beside: true } },
            { shows: 'spans the editor over the whole page at phone width', width: PHONE, read: docked, expected: { edges: [0, 0, 0], beside: false } },
            {
                shows: 'draws the entries panel and keeps the profile fields out of view',
                width: DESKTOP,
                read: () => {
                    const editor = document.querySelector('[role="dialog"]');
                    const create = [...(editor?.querySelectorAll('button') ?? [])].find(({ textContent }) => textContent === 'New project');
                    const named = editor?.querySelector('input[name="name"]');
                    return create === undefined ? null : { entries: create.checkVisibility(), profile: named?.checkVisibility() === true };
                },
                expected: { entries: true, profile: false },
            },
            {
                shows: 'puts each focal point thumb at 20 and 80 along its track beside the value it shows',
                width: DESKTOP,
                act: (page: Page) => editorDialog(page).getByRole('tab', { name: 'Profile and hero' }).click(),
                read: () => {
                    const editor = document.querySelector('[role="dialog"]');
                    return Array.from(editor?.querySelectorAll('[role="group"]:has(input[type="range"])') ?? [], (slider) => {
                        const [track, thumb] = [slider.lastElementChild, slider.lastElementChild?.firstElementChild].map((element) => element?.getBoundingClientRect());
                        return track === undefined || thumb === undefined ? null : { value: slider.querySelector('output')?.textContent, along: Math.round(((thumb.left + thumb.width / 2 - track.left) / track.width) * 100) };
                    });
                },
                expected: [
                    { value: '20', along: 20 },
                    { value: '80', along: 80 },
                ],
                gecko: true,
            },
            {
                shows: 'opens Add to entry as a menu in front of the editor with one item per entry and focus inside',
                width: DESKTOP,
                act: async (page: Page) => {
                    await openFiles(page);
                    await editorDialog(page).getByRole('row', { name: 'harbour-section.png' }).getByRole('button').click();
                    await editorDialog(page).getByRole('button', { name: 'Add to entry' }).click();
                },
                read: () => {
                    const menu = document.querySelector('[role="menu"]');
                    const items = [...(menu?.querySelectorAll('[role="menuitem"]') ?? [])];
                    const second = items.at(1)?.getBoundingClientRect();
                    return menu === null || second === undefined
                        ? null
                        : {
                              items: items.map(({ textContent }) => textContent),
                              front: document.elementFromPoint(second.left + second.width / 2, second.top + second.height / 2)?.textContent ?? null,
                              focused: menu.contains(document.activeElement),
                          };
                },
                expected: { items: ['Harbour Library', 'Timber Joints', 'Quay Pavilion', 'Tide Archive'], front: 'Timber Joints', focused: true },
                gecko: true,
            },
            {
                shows: 'opens the Remove entry confirmation in front of the editor with focus on Keep and Save draft out of reach',
                width: DESKTOP,
                act: (page: Page) =>
                    editorDialog(page)
                        .getByRole('list', { name: 'Projects and studies' })
                        .getByRole('listitem')
                        .filter({ has: page.getByRole('button', { name: /^Harbour Library/u }) })
                        .getByRole('button', { name: 'Remove entry' })
                        .click(),
                read: () => {
                    const dialog = document.querySelector('[role="alertdialog"]');
                    const saveButton = [...document.querySelectorAll('[role="dialog"] button')].find(({ textContent }) => textContent === 'Save draft');
                    const keepButton = [...(dialog?.querySelectorAll('button') ?? [])].find(({ textContent }) => textContent === 'Keep');
                    const [keep, save] = [keepButton, saveButton].map((element) => element?.getBoundingClientRect());
                    const portal = dialog?.closest('[data-dialog-portal]');
                    const atSave = save === undefined ? null : document.elementFromPoint(save.left + save.width / 2, save.top + save.height / 2);
                    return dialog === null || keep === undefined || save === undefined
                        ? null
                        : {
                              focused: document.activeElement?.textContent ?? null,
                              front: document.elementFromPoint(keep.left + keep.width / 2, keep.top + keep.height / 2)?.textContent ?? null,
                              covered: atSave !== null && atSave !== saveButton && portal?.contains(atSave) === true,
                          };
                },
                expected: { focused: 'Keep', front: 'Keep', covered: true },
            },
            {
                shows: 'opens one option per destination in front of the editor',
                width: DESKTOP,
                act: async (page: Page) => {
                    await openFiles(page);
                    await editorDialog(page).getByLabel('Destination for new files').click();
                },
                read: () => {
                    const editor = document.querySelector('[role="dialog"]');
                    const select = [...(editor?.querySelectorAll('label') ?? [])].find(({ textContent }) => textContent === 'Destination for new files')?.control;
                    const options = select instanceof HTMLSelectElement && select.matches(':open') ? [...select.options] : [];
                    const first = options.at(0)?.getBoundingClientRect();
                    return first === undefined
                        ? null
                        : {
                              options: options.map(({ textContent }) => textContent),
                              front: document.elementFromPoint(first.left + first.width / 2, first.top + first.height / 2)?.textContent ?? null,
                          };
                },
                expected: {
                    options: ['Library', 'Hero (one file)', 'Harbour Library · Project', 'Timber Joints · Study', 'Quay Pavilion · Project', 'Tide Archive · Project'],
                    front: 'Library',
                },
            },
            { shows: 'sets the sequence list beside the composition it edits at desktop width', width: DESKTOP, act: openSequence, read: sequenced, expected: { list: true, toggle: false, beside: true } },
            { shows: 'hides the sequence list behind Choose at phone width', width: PHONE, act: openSequence, read: sequenced, expected: { list: false, toggle: true, beside: false } },
        ],
    },
} as const;

const Rendering = {
    content: {
        files: [
            { asset: section, bytes: PIXEL },
            { asset: room, bytes: PIXEL },
            { asset: panorama, bytes: PIXEL },
            { asset: drawings, bytes: SHEET },
        ],
        portfolio: {
            name: 'Studio Rasm',
            introduction: 'Housing, civic buildings, and studies of timber construction.',
            hero: { kind: 'image', assetId: room.id, role: 'photograph', alt: 'Reading room', framing: { mode: 'cover', x: 20, y: 80 } },
            entries: [
                {
                    id: '7f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f',
                    kind: 'project',
                    title: 'Harbour Library',
                    compositions: [
                        ...(['left', 'center', 'right'] as const).flatMap((align, column) => (['full', 'medium', 'small'] as const).map((scale, row) => ({ id: `4c0d1e2f-5a6b-4c7d-8e9f-0000000000${column}${row}`, items: [{ kind: 'image', assetId: panorama.id, role: 'drawing' }], scale, align }))),
                        {
                            id: '4c0d1e2f-5a6b-4c7d-8e9f-000000000030',
                            items: [
                                { kind: 'image', assetId: section.id, role: 'drawing' },
                                { kind: 'image', assetId: room.id, role: 'photograph', framing: { mode: 'contain' } },
                            ],
                        },
                    ],
                },
                { id: '0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d', kind: 'study', title: 'Timber Joints' },
                { id: '3c1f0e52-8a47-4d19-b6c3-2e5d7a9f1b04', kind: 'project', title: 'Quay Pavilion', compositions: [{ id: '4c0d1e2f-5a6b-4c7d-8e9f-000000000040', items: [{ kind: 'pdf', assetId: drawings.id, page: 1 }] }] },
                { id: '9d2e4b61-5f38-4c07-a1d4-6b8c0e2f3a15', kind: 'project', title: 'Tide Archive', cover: { kind: 'image', assetId: section.id, role: 'drawing' } },
            ],
        },
    } as const satisfies Published,
    visit: async (page: Page, { path, width, act }: Rendering) => {
        page.setDefaultTimeout(10_000);
        await page.setViewportSize({ width, height: 900 });
        await page.goto(path);
        await act?.(page);
    },
    cases: Record.toEntries(drawn).flatMap(([viewer, { path, rows }]) => rows.map((row): Rendering => ({ ...row, viewer, path }))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rendering };
