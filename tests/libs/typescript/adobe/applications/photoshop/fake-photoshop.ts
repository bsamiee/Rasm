import { layer } from '@effect/vitest';
import { Photoshop } from '@rasm/photoshop/application';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import { Context, Deferred, Effect, Function, Layer } from 'effect';
import type { constants } from 'photoshop';
import type { ActionDescriptor, HistoryStateInfo, HistorySuspension } from 'photoshop/dom/CoreModules';
import { vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const CONSTANTS = {
    DialogModes: { ERROR: 'silent' },
    SelectionType: { REPLACE: 'set', EXTEND: 'addTo', DIMINISH: 'subtractFrom', INTERSECT: 'intersectWith' },
    ToolType: { BRUSH: 'paintbrushTool', PENCIL: 'pencilTool' },
    ShapeOperation: { SHAPEXOR: 'xor' },
    PointKind: { CORNERPOINT: 'cornerPoint' },
} as const satisfies { readonly [Kind in keyof typeof constants]?: { readonly [Member in keyof (typeof constants)[Kind]]?: string } };

// --- [TYPES] ---------------------------------------------------------------------------

class PhotoshopLayer {
    readonly typename = 'Layer';
    readonly id: number;
    readonly document: PhotoshopDocument;
    readonly parent: PhotoshopLayer | null;
    bounds = { left: 8, top: 9, right: 17, bottom: 23 };
    layers: PhotoshopLayer[] = [];
    visible = true;
    readonly translate = vi.fn<(dx: number, dy: number) => Promise<void>>(() => Promise.resolve());

    constructor(id: number, document: PhotoshopDocument, parent: PhotoshopLayer | null = null) {
        this.id = id;
        this.document = document;
        this.parent = parent;
    }
}
class PhotoshopDocument {
    readonly typename = 'Document';
    readonly id: number;
    layers: PhotoshopLayer[] = [];
    activeLayers: PhotoshopLayer[] = [];
    readonly pathItems: unknown[] = [];
    readonly selection = {
        selectRectangle: vi.fn<(bounds: unknown, mode: string) => Promise<void>>(() => Promise.resolve()),
        selectEllipse: vi.fn<(bounds: unknown, mode: string) => Promise<void>>(() => Promise.resolve()),
        selectRow: vi.fn<(y: number, mode: string) => Promise<void>>(() => Promise.resolve()),
        selectColumn: vi.fn<(x: number, mode: string) => Promise<void>>(() => Promise.resolve()),
        selectPolygon: vi.fn<(points: unknown, mode: string) => Promise<void>>(() => Promise.resolve()),
    };
    readonly crop = vi.fn<(bounds: unknown) => Promise<void>>(() => Promise.resolve());
    readonly duplicate = vi.fn<() => Promise<PhotoshopDocument>>();
    readonly closeWithoutSaving = vi.fn<() => void>();
    readonly saveAs = { png: vi.fn<(file: unknown, options: unknown, asCopy: boolean) => Promise<void>>(() => Promise.resolve()) };

    constructor(id: number) {
        this.id = id;
    }
}

class FakePhotoshop extends Context.Service<FakePhotoshop>()('@rasm/test-photoshop/fake-photoshop/FakePhotoshop', {
    make: Effect.gen(function* () {
        const ready = yield* Deferred.make<void>();
        const listeners = new Set<(event: string, descriptor: unknown) => void>();
        const document = new PhotoshopDocument(41);
        const app = { Document: PhotoshopDocument, Layer: PhotoshopLayer, SubPathInfo: Object, PathPointInfo: Object, documents: [document], activeDocument: document, fonts: new Array<unknown>(), displayDialogs: 'display' };
        const context = {
            hostControl: {
                suspendHistory: vi.fn(({ documentID }: HistoryStateInfo) => Promise.resolve({ historySuspensionID: documentID + 1000 })),
                resumeHistory: vi.fn<(suspension: HistorySuspension, commit: boolean) => Promise<void>>(() => Promise.resolve()),
                registerAutoCloseDocument: vi.fn<(documentID: number) => Promise<void>>(() => Promise.resolve()),
            },
            onCancel: Function.constVoid,
        };
        const action = {
            batchPlay: vi.fn<(commands: ActionDescriptor[], options: object) => Promise<unknown[]>>((commands) => Promise.resolve(commands.map(({ _obj }) => (_obj === 'get' ? { _obj: 'error', result: -25_920, message: 'The object is not currently available.' } : {})))),
            validateReference: vi.fn<(reference: unknown) => boolean>(() => true),
            addNotificationListener: (_names: readonly string[], listener: (event: string, descriptor: unknown) => void) => Promise.resolve(listeners.add(listener)).then(() => Deferred.doneUnsafe(ready, Effect.void)),
            removeNotificationListener: (_names: readonly string[], listener: (event: string, descriptor: unknown) => void) => Promise.resolve(listeners.delete(listener)),
        };
        const core = { getActiveTool: vi.fn<() => Promise<unknown>>(() => Promise.resolve({ classId: 'marqueeRectTool', key: 'rect', title: 'Rectangular Marquee' })), executeAsModal: vi.fn((body: (held: typeof context) => Promise<unknown>, _options: { readonly commandName: string }) => body(context)) };
        const imaging = { getPixels: vi.fn<(options: object) => Promise<unknown>>() };
        vi.stubGlobal('require', fakeRequire({ photoshop: { app, action, constants: CONSTANTS, core, imaging } }));
        return { app, action, core, imaging, constants: CONSTANTS, context, document, ready: Deferred.await(ready), listeners, emit: (event: string, descriptor: unknown) => listeners.forEach((listen) => listen(event, descriptor)) };
    }),
}) {
    static readonly host: Layer.Layer<FakePhotoshop> = Layer.effect(this, this.make);
    static readonly layer: Layer.Layer<Photoshop | FakePhotoshop, Layer.Error<typeof Photoshop.layer>> = Photoshop.layer.pipe(Layer.provideMerge(Layer.merge(this.host, fakeUxpHost)));
    static readonly suite = layer(this.layer, { buildPerTest: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakePhotoshop };
