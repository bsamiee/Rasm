import { layer } from '@effect/vitest';
import { Photoshop } from '@rasm/photoshop/application';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import { Array, Context, Deferred, Effect, Layer, MutableRef, Option, Record, Schema, UndefinedOr } from 'effect';
import type { constants } from 'photoshop';
import type { ActionDescriptor, HistoryStateInfo, ResumeHistorySuspensionOptions } from 'photoshop/dom/CoreModules';
import type { imaging } from 'photoshop/dom/ImagingModule';
import { vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const CONSTANTS = {
    DialogModes: { ERROR: 'silent' },
    DocumentFill: { WHITE: 'white' },
    NewDocumentMode: { RGB: 'RGBColorMode' },
    SelectionType: { REPLACE: 'set', EXTEND: 'addTo', DIMINISH: 'subtractFrom', INTERSECT: 'intersectWith' },
    ToolType: { BRUSH: 'paintbrushTool', PENCIL: 'pencilTool' },
    ShapeOperation: { SHAPEXOR: 'xor' },
    PointKind: { CORNERPOINT: 'cornerPoint' },
} as const satisfies { readonly [Kind in keyof typeof constants]?: { readonly [Member in keyof (typeof constants)[Kind]]?: string } };

// --- [TYPES] ---------------------------------------------------------------------------

const DocumentTarget = Schema.Struct({ _ref: Schema.Literal('document'), _id: Schema.Int });
const Listing = Schema.Struct({ _obj: Schema.Literal('multiGet'), _target: DocumentTarget, extendedReference: Schema.Tuple([Schema.Array(Schema.String), Schema.Struct({ _obj: Schema.Literal('layer'), index: Schema.Int })]) });

interface ImageData {
    readonly width: number;
    readonly height: number;
    readonly components: number;
    readonly pixelFormat: string;
    readonly colorProfile: string;
    readonly getData: (options: imaging.GetDataOptions) => Promise<Uint8Array>;
    readonly dispose: () => void;
}
interface Suspension {
    readonly document: PhotoshopDocument;
    readonly name: string;
}
interface ModalScope {
    readonly isCancelled: boolean;
    readonly onCancel?: () => void;
    readonly suspensions: Map<number, Suspension>;
    readonly closing: Set<number>;
}

type SaveListener = (document: PhotoshopDocument, options?: object, asCopy?: boolean) => void;

class PhotoshopLayer {
    readonly typename = 'Layer';
    readonly id: number;
    readonly name: string;
    readonly document: PhotoshopDocument;
    readonly parent: PhotoshopLayer | null;
    readonly layers: PhotoshopLayer[] = [];
    bounds = { left: 8, top: 9, right: 17, bottom: 23 };
    visible = true;
    readonly translate = vi.fn<(dx: number, dy: number) => Promise<void>>(() => Promise.resolve());

    constructor(id: number, document: PhotoshopDocument, parent: PhotoshopLayer | null = null) {
        this.id = id;
        this.name = `Layer ${id}`;
        this.document = document;
        this.parent = parent;
        (parent ?? document).layers.push(this);
    }

    get shown(): boolean {
        return this.visible && (this.parent?.shown ?? true);
    }
    get lineage(): readonly PhotoshopLayer[] {
        return [this, ...this.layers.flatMap(({ lineage }) => lineage)];
    }
    copyInto(document: PhotoshopDocument, parent: PhotoshopLayer | null = null): void {
        const copy = Object.assign(new PhotoshopLayer(this.id, document, parent), { bounds: this.bounds, visible: this.visible });
        this.layers.forEach((each) => {
            each.copyInto(document, copy);
        });
    }
}
class PhotoshopChannel {
    readonly typename = 'AlphaChannel';
    readonly parent: PhotoshopDocument;
    name: string;

    constructor(parent: PhotoshopDocument, name: string) {
        this.parent = parent;
        this.name = name;
    }
}
class PhotoshopDocument {
    readonly typename = 'Document';
    readonly id: number;
    readonly layers: PhotoshopLayer[] = [];
    readonly channels: PhotoshopChannel[] & { readonly add: () => PhotoshopChannel; readonly getByName: (name: string) => PhotoshopChannel | null };
    activeLayers: PhotoshopLayer[] = [];
    backgroundLayer: PhotoshopLayer | null = null;
    width = 64;
    height = 48;
    readonly pathItems: unknown[] = [];
    readonly historyStates: { readonly name: string }[] = [];
    readonly selection = {
        selectRectangle: vi.fn<(bounds: unknown, mode: string, feather?: number, antiAlias?: boolean) => Promise<void>>(() => Promise.resolve()),
        selectEllipse: vi.fn<(bounds: unknown, mode: string, feather?: number, antiAlias?: boolean) => Promise<void>>(() => Promise.resolve()),
        selectRow: vi.fn<(y: number, mode: string) => Promise<void>>(() => Promise.resolve()),
        selectColumn: vi.fn<(x: number, mode: string) => Promise<void>>(() => Promise.resolve()),
        selectPolygon: vi.fn<(points: unknown, mode: string, feather?: number, antiAlias?: boolean) => Promise<void>>(() => Promise.resolve()),
    };
    readonly duplicate = vi.fn<() => Promise<PhotoshopDocument>>();
    onSave?: SaveListener;
    readonly saveAs = {
        png: (file: object, options?: object, asCopy?: boolean) => {
            const header = new DataView(new ArrayBuffer(24));
            header.setUint32(16, this.width);
            header.setUint32(20, this.height);
            this.onSave?.(this, options, asCopy);
            return Promise.resolve(Reflect.set(file, 'data', header.buffer));
        },
    };

    constructor(id: number) {
        this.id = id;
        this.channels = Object.assign(
            ['Red', 'Green', 'Blue'].map((name) => new PhotoshopChannel(this, name)),
            {
                add: () => {
                    const added = new PhotoshopChannel(this, `Alpha ${this.channels.length - 2}`);
                    this.channels.push(added);
                    return added;
                },
                getByName: (name: string) => this.channels.find((each) => each.name === name) ?? null,
            },
        );
    }

    get lineage(): readonly PhotoshopLayer[] {
        return this.layers.flatMap(({ lineage }) => lineage);
    }
    readonly crop = (bounds: PhotoshopLayer['bounds']): Promise<void> => {
        Object.assign(this, { width: bounds.right - bounds.left, height: bounds.bottom - bounds.top });
        return Promise.resolve();
    };
}

class FakePhotoshop extends Context.Service<FakePhotoshop>()('@rasm/test-photoshop/fake-photoshop/FakePhotoshop', {
    make: Effect.gen(function* () {
        const ready = yield* Deferred.make<void>();
        const listeners = new Set<(event: string, descriptor: unknown) => void>();
        const document = new PhotoshopDocument(41);
        const openDocuments = new Map([[document.id, document]]);
        const lastId = MutableRef.make(200);
        const saving = MutableRef.make<SaveListener>(() => undefined);

        const scopes = MutableRef.make<readonly ModalScope[]>([]);
        const refuse = (number: number) => Promise.reject(Object.assign(new Error('Photoshop refused the call'), { number }));
        const change = <A>(run: (scope: ModalScope) => A): Promise<A> => Array.match(MutableRef.get(scopes), { onEmpty: () => refuse(1000), onNonEmpty: (open) => (open.some(({ isCancelled }) => isCancelled) ? refuse(2) : Promise.resolve(run(Array.lastNonEmpty(open)))) });
        const record = ({ document: owner, name }: Suspension): void => {
            owner.historyStates.push({ name });
        };
        const hostControl = {
            registerAutoCloseDocument: vi.fn((documentID: number) => change(({ closing }) => closing.add(documentID))),
            suspendHistory: ({ documentID, name }: HistoryStateInfo) =>
                change(({ suspensions }) => {
                    const historySuspensionID = documentID + 1000;
                    UndefinedOr.map(openDocuments.get(documentID), (owner) => suspensions.set(historySuspensionID, { document: owner, name }));
                    return { historySuspensionID };
                }),
            resumeHistory: ({ historySuspensionID, finalName }: ResumeHistorySuspensionOptions, commit = true) =>
                change(({ suspensions }) => {
                    const suspension = suspensions.get(historySuspensionID);
                    suspensions.delete(historySuspensionID);
                    Option.map(Option.fromUndefinedOr(commit ? suspension : undefined), (each) => {
                        record({ ...each, name: finalName ?? each.name });
                    });
                }),
        };

        const app = { Document: PhotoshopDocument, Layer: PhotoshopLayer, SubPathInfo: Object, PathPointInfo: Object, documents: [document], activeDocument: document, fonts: Array.empty<unknown>(), displayDialogs: 'display' };
        const add = (id: number): PhotoshopDocument => {
            const added = new PhotoshopDocument(id);
            added.backgroundLayer = new PhotoshopLayer(1, added);
            openDocuments.set(id, added);
            app.documents.push(added);
            return Object.assign(added, { closeWithoutSaving: () => close(added) });
        };
        const duplicate = (source: PhotoshopDocument): PhotoshopDocument => {
            const copy = add(MutableRef.incrementAndGet(lastId));
            copy.layers.splice(0);
            source.layers.forEach((each) => {
                each.copyInto(copy);
            });
            return Object.assign(copy, { onSave: MutableRef.get(saving) });
        };
        const close = (closed: PhotoshopDocument): void => {
            openDocuments.delete(closed.id);
            Object.assign(app, { documents: app.documents.filter((each) => each !== closed) });
        };
        Object.assign(app, { createDocument: () => change(() => add(MutableRef.incrementAndGet(lastId))) });
        document.duplicate.mockImplementation(() => change(() => duplicate(document)));

        const list = ({ _target: { _id: id }, extendedReference: [properties, { index }] }: typeof Listing.Type) => {
            const { backgroundLayer = null, lineage = [] } = openDocuments.get(id) ?? {};
            const elements = [...Array.fromNullishOr(backgroundLayer).filter(() => index === 0), ...lineage.filter((each) => each !== backgroundLayer).toReversed()];
            return { list: elements.map(({ id: layerID, name, visible }) => Record.filter({ layerID, name, visible }, (_, property) => properties.includes(property))) };
        };
        const play = ({ _obj, ...command }: ActionDescriptor): Promise<unknown> => {
            const listing = Option.map(decodeListing({ _obj, ...command }), list);
            return Promise.resolve(Option.getOrElse(listing, () => (_obj === 'get' ? { _obj: 'error', result: -25_920, message: 'The object is not currently available.' } : {})));
        };
        const action = {
            batchPlay: vi.fn<(commands: ActionDescriptor[], options: object) => Promise<unknown[]>>((commands) => Promise.all(commands.map(play))),
            validateReference: (reference: unknown) => Option.exists(decodeDocumentTarget(reference), ({ _id: id }) => openDocuments.has(id)),
            recordAction: vi.fn<(step: object, info: object) => Promise<void>>(() => Promise.resolve()),
            addNotificationListener: (_names: readonly string[], listener: (event: string, descriptor: unknown) => void) => Promise.resolve(listeners.add(listener)).then(() => Deferred.doneUnsafe(ready, Effect.void)),
            removeNotificationListener: (_names: readonly string[], listener: (event: string, descriptor: unknown) => void) => Promise.resolve(listeners.delete(listener)),
        };
        const core = {
            getActiveTool: vi.fn<() => Promise<unknown>>(() => Promise.resolve({ classId: 'marqueeRectTool', key: 'rect', title: 'Rectangular Marquee' })),
            endModalToolState: vi.fn<(commit: boolean) => Promise<void>>(() => Promise.resolve()),
            executeAsModal: vi.fn(async (target: (context: ModalScope & { readonly hostControl: typeof hostControl }) => Promise<unknown>, _options: { readonly commandName: string; readonly timeOut?: number }) => {
                const scope = { isCancelled: false, suspensions: new Map<number, Suspension>(), closing: new Set<number>(), hostControl };
                MutableRef.update(scopes, Array.append(scope));
                await target(scope).finally(() => {
                    MutableRef.update(
                        scopes,
                        Array.filter((open) => open !== scope),
                    );
                    app.documents.filter(({ id }) => scope.closing.has(id)).forEach(close);
                });
                scope.suspensions.forEach(record);
                return scope.isCancelled ? refuse(2) : undefined;
            }),
        };

        const images = new Set<object>();
        const draw = ({ documentID, layerID, targetSize, colorSpace = 'RGB', componentSize = 8, applyAlpha = false }: imaging.GetPixelsOptions) => {
            const { width, height } = openDocuments.get(documentID ?? document.id) ?? document;
            const scale = (targetSize?.height ?? height) / height;
            const components = layerID === undefined || applyAlpha ? 3 : 4;
            const size = { width: width * scale, height: height * scale };
            const imageData: ImageData = {
                ...size,
                components,
                pixelFormat: components === 3 ? colorSpace : `${colorSpace}A`,
                colorProfile: 'sRGB',
                getData: ({ chunky = true }) => Promise.resolve(new Uint8Array(size.width * size.height * components).fill(chunky ? componentSize : 1)),
                dispose: () => {
                    images.delete(imageData);
                },
            };
            images.add(imageData);
            return { imageData, sourceBounds: { left: 0, top: 0, right: width, bottom: height }, level: Math.log2(1 / scale) };
        };
        const pixels = {
            getPixels: vi.fn((options: imaging.GetPixelsOptions) => change(() => draw(options))),
            encodeImageData: vi.fn(({ imageData }: { readonly imageData: ImageData }) => (images.has(imageData) && imageData.pixelFormat === 'RGB' ? change(() => new Uint8Array([0xff, 0xd8, imageData.width, imageData.height])) : refuse(-1))),
        };

        const createFile = () => {
            const file: { data: ArrayBuffer; readonly read: () => Promise<ArrayBuffer> } = { data: new ArrayBuffer(0), read: () => Promise.resolve(file.data) };
            return Promise.resolve(file);
        };
        const uxp = { storage: { formats: { binary: 'binary' }, localFileSystem: { getTemporaryFolder: () => Promise.resolve({ createFile }) } } };
        vi.stubGlobal('require', fakeRequire({ photoshop: Object.create({ app, action, constants: CONSTANTS, core, imaging: pixels }), uxp }));

        const cancel = (): void => {
            MutableRef.get(scopes).forEach((scope) => {
                Object.assign(scope, { isCancelled: true });
                scope.onCancel?.();
            });
        };
        return {
            app,
            action,
            core,
            hostControl,
            onSave: (listener: SaveListener) => MutableRef.set(saving, listener),
            imaging: pixels,
            constants: CONSTANTS,
            cancel,
            document,
            openDocuments,
            images,
            add,
            close,
            ready: Deferred.await(ready),
            listeners,
            emit: (event: string, descriptor: unknown) => listeners.forEach((listen) => listen(event, descriptor)),
        };
    }),
}) {
    static readonly host: Layer.Layer<FakePhotoshop> = Layer.effect(this, this.make);
    static readonly layer: Layer.Layer<Photoshop | FakePhotoshop, Layer.Error<typeof Photoshop.layer>> = Photoshop.layer.pipe(Layer.provideMerge(Layer.merge(this.host, fakeUxpHost)));
    static readonly suite = layer(this.layer, { buildPerTest: true });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeListing = Schema.decodeUnknownOption(Listing);
const decodeDocumentTarget = Schema.decodeUnknownOption(DocumentTarget);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakePhotoshop };
