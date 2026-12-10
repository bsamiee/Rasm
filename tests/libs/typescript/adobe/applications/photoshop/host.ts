import { Specifier } from '@rasm/object-model/specifier';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { Deferred, Effect, Function, Option, Schema } from 'effect';
import type { ActionDescriptor, HistoryStateInfo, HistorySuspension } from 'photoshop/dom/CoreModules';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Listener = (event: string, descriptor: unknown) => void;

// --- [MODELS] --------------------------------------------------------------------------

class Layer {
    readonly id: number;
    readonly bounds = { left: 8, top: 9, right: 17, bottom: 23 };
    readonly document: Document;
    readonly parent: Layer | null;
    layers: Layer[] = [];
    visible = true;
    readonly translate = vi.fn<(dx: number, dy: number) => Promise<void>>(() => Promise.resolve());

    constructor(id: number, document: Document, parent: Layer | null = null) {
        this.id = id;
        this.document = document;
        this.parent = parent;
    }
}
class PathPointInfo {
    anchor: readonly number[] = [];
    leftDirection: readonly number[] = [];
    rightDirection: readonly number[] = [];
    kind = '';
}
class SubPathInfo {
    closed = false;
    operation = '';
    entireSubPath: readonly PathPointInfo[] = [];
}
class Document {
    readonly id: number;
    layers: Layer[] = [];
    activeLayers: Layer[] = [];
    readonly selection = {
        selectRectangle: vi.fn<(bounds: unknown, mode: string) => Promise<void>>(() => Promise.resolve()),
        selectEllipse: vi.fn<(bounds: unknown, mode: string) => Promise<void>>(() => Promise.resolve()),
        selectPolygon: vi.fn<(points: unknown, mode: string) => Promise<void>>(() => Promise.resolve()),
    };
    readonly crop = vi.fn<(bounds: unknown) => Promise<void>>(() => Promise.resolve());
    readonly closeWithoutSaving = vi.fn<() => void>();
    readonly saveAs = { png: vi.fn<(file: unknown, options: unknown, asCopy: boolean) => Promise<void>>(() => Promise.resolve()) };
    readonly duplicate = vi.fn<() => Promise<Document>>();
    readonly pathItems: unknown[] = [];

    constructor(id: number) {
        this.id = id;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const hosted = Effect.fnUntraced(function* () {
    const ready = yield* Deferred.make<void>();
    const cancelled = yield* Deferred.make<() => void>();
    const listeners = new Set<Listener>();
    const doc = new Document(41);
    const app = { Document, Layer, SubPathInfo, PathPointInfo, documents: [doc], activeDocument: Option.getOrNull(Option.some(doc)), fonts: new Array<unknown>(), displayDialogs: 'display' };
    const cancellation: { callback: (() => void) | undefined } = { callback: undefined };
    const context = {
        get onCancel() {
            return cancellation.callback;
        },
        set onCancel(callback: (() => void) | undefined) {
            cancellation.callback = callback;
            Option.fromUndefinedOr(callback).pipe(Option.match({ onNone: Function.constVoid, onSome: (cb) => Deferred.doneUnsafe(cancelled, Effect.succeed(cb)) }));
        },
        hostControl: {
            suspendHistory: vi.fn(({ documentID }: HistoryStateInfo) => Promise.resolve({ historySuspensionID: documentID + 1000 })),
            resumeHistory: vi.fn<(_suspension: HistorySuspension, _commit: boolean) => Promise<void>>(() => Promise.resolve()),
            registerAutoCloseDocument: vi.fn<(_documentID: number) => Promise<void>>(() => Promise.resolve()),
        },
    };
    const action = {
        batchPlay: vi.fn<(_commands: ActionDescriptor[], _options: unknown) => Promise<unknown[]>>(() => Promise.resolve([])),
        validateReference: vi.fn<(_reference: unknown) => boolean>(() => true),
        addNotificationListener: vi.fn<(_names: string[], _listener: Listener) => Promise<void>>((_names, listener) => {
            listeners.add(listener);
            Deferred.doneUnsafe(ready, Effect.void);
            return Promise.resolve();
        }),
        removeNotificationListener: vi.fn<(_names: string[], _listener: Listener) => Promise<void>>((_names, listener) => {
            listeners.delete(listener);
            return Promise.resolve();
        }),
    };
    const core = {
        getActiveTool: vi.fn<() => Promise<unknown>>(() => Promise.resolve({ classId: 'marqueeRectTool', key: 'rect', title: 'Rectangular Marquee' })),
        executeAsModal: vi.fn((body: (held: typeof context) => Promise<unknown>, _options: { readonly commandName: string }) => body(context)),
    };
    const module = { app, action, core };
    yield* UxpHostFixture.stubHostRequire({ photoshop: module });
    return { ...module, doc, context, ready, cancelled, listeners, emit: (event: string, descriptor: unknown) => listeners.forEach((listen) => listen(event, descriptor)) };
});

const requested = Schema.decodeEffect(Specifier.FromString);

// --- [COMPOSITION] ---------------------------------------------------------------------

const forward = (name: string) =>
    new Proxy(
        {},
        {
            get: (_target, key): unknown => {
                const hostedModule: unknown = globalThis.require('photoshop');
                const section: unknown = typeof hostedModule === 'object' && hostedModule !== null ? Reflect.get(hostedModule, name) : undefined;
                return typeof section === 'object' && section !== null ? Reflect.get(section, key) : undefined;
            },
        },
    );
const Host = {
    hosted,
    requested,
    Document,
    Layer,
    module: {
        constants: {
            DialogModes: { ALL: 'display', ERROR: 'silent' },
            SelectionType: { REPLACE: 'set', EXTEND: 'addTo', DIMINISH: 'subtractFrom', INTERSECT: 'intersectWith' },
            ToolType: { BRUSH: 'paintbrushTool', PENCIL: 'pencilTool' },
            ShapeOperation: { SHAPEXOR: 'xor' },
            PointKind: { CORNERPOINT: 'cornerPoint' },
        },
        app: forward('app'),
        action: forward('action'),
        core: forward('core'),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
