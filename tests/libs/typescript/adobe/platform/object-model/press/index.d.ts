export declare namespace Press {
    class Enumeration {
        readonly name: string;
        static readonly constructorName: 'Enumeration';
    }
    const Justification: typeof Enumeration & { readonly LEFT: number; readonly RIGHT: number };
    enum SaveOptions {
        YES = 1,
        NO = 2,
    }
    enum Mode {
        SCREEN = 'screen',
        PRINT = 'print',
    }
    class Base {
        readonly id: number;
    }
    class Page {
        readonly number: number;
    }
    class Asset {
        readonly path: string;
    }
    /** @collection Page */
    interface Pages {
        item(index: number): Page;
        [Symbol.iterator](): Iterator<Page>;
    }
    /**
     * Document the editor holds
     * @minVersion 18.0
     */
    class Document extends Base {
        readonly name: string;
        static readonly maximum: number;
        readonly ready: Promise<Page>;
        /** Tint percentage (Range: 0 to 100) */
        tint?: number;
        selection: Page | Asset;
        caption: string | Page;
        pages: Page[];
        readonly pageCollection: Pages;
        get focus(): Page;
        set focus(value: Page | Asset);
        readonly holders: Holder[];
        bounds: Bounds;
        /** @deprecated Use `pages` instead */
        readonly sheets: Page[];
        /** @deprecated */
        print(): void;
        close(saving: SaveOptions): void;
        /** @since 19.1 */
        static open(path: string): Promise<Document>;
        /** @param opacity Opacity (Range: 0 to 1) */
        place(page: Page, opacity?: number): Promise<Asset>;
        place(asset: Asset, target: Page, ...notes: string[]): Promise<Asset>;
    }
    type Bounds = [top: number, left: number];
    type Holder = Base | Document;
    type Settings = { value: number };
    const settings: Settings;
    const app: { readonly activeDocument: Document };
}
