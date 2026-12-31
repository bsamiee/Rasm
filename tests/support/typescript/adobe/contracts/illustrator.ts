import { Schema } from 'effect';
import { HostContract } from '#/host-contract';

// --- [VALUES] --------------------------------------------------------------------------

const illustratorContract = new HostContract({
    application: 'ILST',
    module: 'illustrator',
    state: Schema.Struct({ document: Schema.String, item: Schema.String }),
    open: ({ app }: { readonly app: { readonly documents: { readonly add: () => Document }; readonly getSelectedToolName: () => string; readonly selectTool: (name: string) => void; readonly userInteractionLevel: unknown } }) => {
        const document = app.documents.add();
        const item = document.pathItems.rectangle(40, 10, 30, 20);
        return { document: document.fullName.toString(), item: item.uuid };
    },
    close: (_, { document }) => {
        resolve(`/document[@fullName="${document}"]`).close(SaveOptions.DONOTSAVECHANGES);
    },
    cases: [
        { name: 'resolves a page item by its UUID in the document its full name names', run: (_, { document, item }) => resolve(`/document[@fullName="${document}"]/pageItem[@uuid="${item}"]`).uuid, expected: ({ item }) => item },
        { name: 'answers a page item with the document holding it', run: (_, { document, item }) => resolve(`/document[@fullName="${document}"]/pageItem[@uuid="${item}"]`).parentDocument.fullName.toString(), expected: ({ document }) => document },
        {
            name: 'bounds a document, an artboard and a page item by left, top, right and bottom, top above bottom',
            run: (_, { document, item }) => {
                const { visibleBounds, artboards } = resolve(`/document[@fullName="${document}"]`);
                return [visibleBounds, artboards[0]?.artboardRect ?? [], resolve(`/document[@fullName="${document}"]/pageItem[@uuid="${item}"]`).visibleBounds].map(([left = 0, top = 0, right = 0, bottom = 0, ...rest]) => left < right && bottom < top && rest.length === 0);
            },
            expected: () => [true, true, true],
        },
        {
            name: 'keeps each option its constructor is given',
            run: () => {
                const { resolution, transparency, antiAliasing } = new ImageCaptureOptions({ resolution: 144, transparency: false, antiAliasing: false });
                return [resolution, transparency, antiAliasing];
            },
            expected: () => [144, false, false],
        },
        {
            name: 'writes the bounds it captures as a PNG of one pixel a point at 72, and of two at 144',
            run: async (_, { document }) => {
                const { formats, localFileSystem } = require('uxp').storage;
                const folder = await localFileSystem.getTemporaryFolder();
                const measure = async (resolution: number) => {
                    const file = await folder.createFile(`contract-${resolution}.png`, { overwrite: true });
                    resolve(`/document[@fullName="${document}"]`).imageCapture(file, [0, 48, 64, 0], new ImageCaptureOptions({ resolution, transparency: true, antiAliasing: true }));
                    const header = new DataView(await file.read({ format: formats.binary }));
                    await file.delete();
                    return [header.getUint32(16), header.getUint32(20)];
                };
                return [await measure(72), await measure(144)];
            },
            expected: () => [
                [64, 48],
                [128, 96],
            ],
        },
        {
            name: 'paints an empty place in the matte color set on its options',
            run: async (_, { document }) => {
                const { formats, localFileSystem } = require('uxp').storage;
                const folder = await localFileSystem.getTemporaryFolder();
                const paint = async (color: object) => {
                    const file = await folder.createFile('contract-matte.png', { overwrite: true });
                    const options = Object.assign(new ImageCaptureOptions({ resolution: 72, transparency: false, antiAliasing: true }), { matte: true, matteColor: Object.assign(new RGBColor(), color) });
                    resolve(`/document[@fullName="${document}"]`).imageCapture(file, [0, 8, 8, 0], options);
                    const bytes = new Uint8Array(await file.read({ format: formats.binary }));
                    await file.delete();
                    return bytes.join(' ');
                };
                const red = await paint({ red: 255, green: 0, blue: 0 });
                return [red === (await paint({ red: 255, green: 0, blue: 0 })), red === (await paint({ red: 0, green: 0, blue: 255 }))];
            },
            expected: () => [true, false],
        },
        {
            name: 'takes the level that keeps alerts away, which is a text, and answers it',
            run: ({ app }) => {
                const before = app.userInteractionLevel;
                const { userInteractionLevel } = Object.assign(app, { userInteractionLevel: UserInteractionLevel.DONTDISPLAYALERTS });
                Object.assign(app, { userInteractionLevel: before });
                return [typeof userInteractionLevel, userInteractionLevel === UserInteractionLevel.DONTDISPLAYALERTS];
            },
            expected: () => ['string', true],
        },
        {
            name: 'answers the name of a tool it selected',
            run: ({ app }) => {
                const before = app.getSelectedToolName();
                app.selectTool('Adobe Direct Select Tool');
                const selected = app.getSelectedToolName();
                app.selectTool(before);
                return selected;
            },
            expected: () => 'Adobe Direct Select Tool',
        },
    ],
});

// --- [TYPES] ---------------------------------------------------------------------------

type Rect = readonly number[];

interface CaptureFile {
    readonly read: (options: { readonly format: unknown }) => Promise<ArrayBuffer>;
    readonly delete: () => Promise<unknown>;
}

interface Document {
    readonly fullName: { readonly toString: () => string };
    readonly visibleBounds: Rect;
    readonly artboards: ArrayLike<{ readonly artboardRect: Rect }>;
    readonly pathItems: { readonly rectangle: (top: number, left: number, width: number, height: number) => PageItem };

    readonly imageCapture: (file: CaptureFile, bounds: Rect, options: object) => void;
    readonly close: (saving: unknown) => void;
}

interface PageItem {
    readonly uuid: string;
    readonly visibleBounds: Rect;
    readonly parentDocument: Document;
}

declare const require: (id: 'uxp') => { readonly storage: { readonly formats: { readonly binary: unknown }; readonly localFileSystem: { readonly getTemporaryFolder: () => Promise<{ readonly createFile: (name: string, options: { readonly overwrite: boolean }) => Promise<CaptureFile> }> } } };
declare const resolve: { (specifier: `/document[${string}]/pageItem[${string}]`): PageItem; (specifier: `/document[${string}]`): Document };

declare const SaveOptions: { readonly DONOTSAVECHANGES: unknown };
declare const UserInteractionLevel: { readonly DONTDISPLAYALERTS: unknown };

declare const ImageCaptureOptions: new (options: object) => { readonly resolution?: number; readonly transparency?: boolean; readonly antiAliasing?: boolean };
declare const RGBColor: new () => object;

// --- [EXPORTS] -------------------------------------------------------------------------

export { illustratorContract };
