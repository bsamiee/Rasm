import { layer } from '@effect/vitest';
import { Photoshop } from '@rasm/photoshop/application';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import { Array, Context, Deferred, Effect, Layer, MutableRef, Option } from 'effect';
import type { constants } from 'photoshop';
import type { ActionDescriptor, HistoryStateInfo, ResumeHistorySuspensionOptions } from 'photoshop/dom/CoreModules';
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
    readonly historyStates: { readonly name: string }[] = [];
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

interface Suspension {
    readonly document: PhotoshopDocument;
    readonly name: string;
}
interface ModalScope {
    readonly isCancelled: boolean;
    readonly onCancel?: () => void;
    readonly suspensions: Map<number, Suspension>;
}

class FakePhotoshop extends Context.Service<FakePhotoshop>()('@rasm/test-photoshop/fake-photoshop/FakePhotoshop', {
    make: Effect.gen(function* () {
        const ready = yield* Deferred.make<void>();
        const listeners = new Set<(event: string, descriptor: unknown) => void>();
        const document = new PhotoshopDocument(41);
        const app = { Document: PhotoshopDocument, Layer: PhotoshopLayer, SubPathInfo: Object, PathPointInfo: Object, documents: [document], activeDocument: document, fonts: Array.empty<unknown>(), displayDialogs: 'display' };
        const scopes = MutableRef.make<readonly ModalScope[]>([]);
        const refuse = (number: number) => Promise.reject(Object.assign(new Error('Photoshop refused the call'), { number }));
        const change = <A>(run: (scope: ModalScope) => A): Promise<A> => Array.match(MutableRef.get(scopes), { onEmpty: () => refuse(1000), onNonEmpty: (open) => (open.some(({ isCancelled }) => isCancelled) ? refuse(2) : Promise.resolve(run(Array.lastNonEmpty(open)))) });
        const record = ({ document: owner, name }: Suspension): void => {
            owner.historyStates.push({ name });
        };
        const hostControl = {
            suspendHistory: ({ documentID, name }: HistoryStateInfo) =>
                change(({ suspensions }) => {
                    const historySuspensionID = documentID + 1000;
                    app.documents
                        .filter(({ id }) => id === documentID)
                        .forEach((owner) => {
                            suspensions.set(historySuspensionID, { document: owner, name });
                        });
                    return { historySuspensionID };
                }),
            resumeHistory: ({ historySuspensionID, finalName }: ResumeHistorySuspensionOptions, commit = true) =>
                change(({ suspensions }) => {
                    const suspension = suspensions.get(historySuspensionID);
                    suspensions.delete(historySuspensionID);
                    Option.map(Option.fromUndefinedOr(commit ? suspension : undefined), (held) => {
                        record({ ...held, name: finalName ?? held.name });
                    });
                }),
            registerAutoCloseDocument: vi.fn<(documentID: number) => Promise<void>>(() => Promise.resolve()),
        };
        const action = {
            batchPlay: vi.fn<(commands: ActionDescriptor[], options: object) => Promise<unknown[]>>((commands) => Promise.resolve(commands.map(({ _obj }) => (_obj === 'get' ? { _obj: 'error', result: -25_920, message: 'The object is not currently available.' } : {})))),
            validateReference: vi.fn<(reference: unknown) => boolean>(() => true),
            addNotificationListener: (_names: readonly string[], listener: (event: string, descriptor: unknown) => void) => Promise.resolve(listeners.add(listener)).then(() => Deferred.doneUnsafe(ready, Effect.void)),
            removeNotificationListener: (_names: readonly string[], listener: (event: string, descriptor: unknown) => void) => Promise.resolve(listeners.delete(listener)),
        };
        const core = {
            getActiveTool: vi.fn<() => Promise<unknown>>(() => Promise.resolve({ classId: 'marqueeRectTool', key: 'rect', title: 'Rectangular Marquee' })),
            endModalToolState: vi.fn<(commit: boolean) => Promise<void>>(() => Promise.resolve()),
            executeAsModal: vi.fn(async (target: (context: ModalScope & { readonly hostControl: typeof hostControl }) => Promise<unknown>, _options: { readonly commandName: string; readonly timeOut?: number }) => {
                const scope = { isCancelled: false, suspensions: new Map<number, Suspension>(), hostControl };
                MutableRef.update(scopes, Array.append(scope));
                await target(scope).finally(() => {
                    MutableRef.update(
                        scopes,
                        Array.filter((open) => open !== scope),
                    );
                });
                scope.suspensions.forEach(record);
                return scope.isCancelled ? refuse(2) : undefined;
            }),
        };
        const imaging = { getPixels: vi.fn<(options: object) => Promise<unknown>>() };
        vi.stubGlobal('require', fakeRequire({ photoshop: { app, action, constants: CONSTANTS, core, imaging } }));
        const cancel = (): void => {
            MutableRef.get(scopes).forEach((scope) => {
                Object.assign(scope, { isCancelled: true });
                scope.onCancel?.();
            });
        };
        return { app, action, core, hostControl, imaging, constants: CONSTANTS, cancel, document, ready: Deferred.await(ready), listeners, emit: (event: string, descriptor: unknown) => listeners.forEach((listen) => listen(event, descriptor)) };
    }),
}) {
    static readonly host: Layer.Layer<FakePhotoshop> = Layer.effect(this, this.make);
    static readonly layer: Layer.Layer<Photoshop | FakePhotoshop, Layer.Error<typeof Photoshop.layer>> = Photoshop.layer.pipe(Layer.provideMerge(Layer.merge(this.host, fakeUxpHost)));
    static readonly suite = layer(this.layer, { buildPerTest: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakePhotoshop };
