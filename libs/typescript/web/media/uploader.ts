import type { Body, Meta, State, Uppy, UppyEventMap, UppyFile } from '@uppy/core';
import { Effect, FiberSet, type Types } from 'effect';
import { Atom } from 'effect/reactivity';
import { MediaError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type UploadError<M extends Meta, B extends Body> = Parameters<UppyEventMap<M, B>['upload-error']>[1];
type Processor = (fileIDs: string[]) => Promise<void>;
type Registration = readonly [add: (fn: Processor) => void, remove: (fn: Processor) => void, processor: Processor];
interface UploadStages<M extends Meta, B extends Body, E extends UploadError<M, B>, R> {
    readonly prepare?: { readonly run: (file: UppyFile<M, B>, data: Blob) => Effect.Effect<Partial<M>, E, R>; readonly message?: string };
    readonly finish?: { readonly run: (file: UppyFile<M, B>) => Effect.Effect<void, E, R>; readonly message?: string };
}
interface StageExecution<E, R> {
    readonly progressEvent: 'preprocess-progress' | 'postprocess-progress';
    readonly completeEvent: 'preprocess-complete' | 'postprocess-complete';
    readonly defectReason: 'Unreadable' | 'Unavailable';
    readonly message?: string;
    readonly execute: Effect.Effect<void, E, R>;
}

// --- [SERVICES] ------------------------------------------------------------------------

class Uploader<M extends Meta = Meta, B extends Body = Record<string, never>> {
    static readonly process = Effect.fn('Uploader.process')(function* <ItemMeta extends Meta, ItemBody extends Body, E extends UploadError<ItemMeta, ItemBody>, R>(uppy: Uppy<ItemMeta, ItemBody>, stages: UploadStages<ItemMeta, ItemBody, E, R>, { concurrency }: { readonly concurrency: Types.Concurrency }) {
        const run = yield* FiberSet.makeRuntimePromise<R>();
        const registrations: readonly Registration[] = [
            ...(stages.prepare === undefined ? [] : [[uppy.addPreProcessor.bind(uppy), uppy.removePreProcessor.bind(uppy), makeProcessor(uppy, run, concurrency, prepareFile(uppy, stages.prepare))] as const]),
            ...(stages.finish === undefined ? [] : [[uppy.addPostProcessor.bind(uppy), uppy.removePostProcessor.bind(uppy), makeProcessor(uppy, run, concurrency, finishFile(uppy, stages.finish))] as const]),
        ];
        yield* Effect.forEach(registrations, registerProcessor, { discard: true });
    });

    readonly atom: Atom.Atom<Uppy<M, B>>;

    constructor(create: (get: Atom.AtomContext) => Uppy<M, B>, { keepAlive = false }: { readonly keepAlive?: boolean } = {}) {
        const atom = Atom.make((get) => {
            const uppy = create(get);
            get.addFinalizer(() => uppy.destroy());
            return uppy;
        });
        this.atom = keepAlive ? Atom.keepAlive(atom) : atom;
    }

    select<A>(select: (state: State<M, B>) => A): Atom.Atom<A> {
        return Atom.make((get) => {
            const current = get(this.atom);
            get.addFinalizer(current.store.subscribe((_, next) => get.setSelf(select(next))));
            return select(current.getState());
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const awaitRemoval = <M extends Meta, B extends Body>(uppy: Uppy<M, B>, fileId: string) =>
    Effect.callback<void>((resume) => {
        if (uppy.getState().files[fileId] === undefined) {
            resume(Effect.void);
            return Effect.void;
        }
        const onRemoved = (item: UppyFile<M, B>) => {
            if (item.id === fileId) {
                uppy.off('file-removed', onRemoved);
                resume(Effect.void);
            }
        };
        uppy.on('file-removed', onRemoved);
        return Effect.sync(() => {
            uppy.off('file-removed', onRemoved);
        });
    });
const applyMeta =
    <M extends Meta, B extends Body>(uppy: Uppy<M, B>, fileId: string) =>
    (meta: Partial<M>) =>
        Effect.sync(() => {
            const current = uppy.getState().files[fileId];
            if (current !== undefined) {
                uppy.setFileMeta(fileId, { ...current.meta, ...meta });
            }
        });
const runStage = <M extends Meta, B extends Body, E extends UploadError<M, B>, R>(uppy: Uppy<M, B>, file: UppyFile<M, B>, stage: StageExecution<E, R>) =>
    Effect.scoped(
        Effect.acquireRelease(
            Effect.sync(() => uppy.emit(stage.progressEvent, file, { mode: 'indeterminate', ...(stage.message === undefined ? {} : { message: stage.message }) })),
            () => Effect.sync(() => uppy.emit(stage.completeEvent, file)),
        ).pipe(
            Effect.andThen(stage.execute),
            Effect.catchDefect(MediaError.of(stage.defectReason, file.name)),
            Effect.catch((error) => Effect.sync(() => uppy.emit('upload-error', file, error))),
            Effect.raceFirst(awaitRemoval(uppy, file.id)),
        ),
    );
const prepareFile =
    <M extends Meta, B extends Body, E extends UploadError<M, B>, R>(uppy: Uppy<M, B>, stage: NonNullable<UploadStages<M, B, E, R>['prepare']>) =>
    (file: UppyFile<M, B> | undefined) =>
        file?.data instanceof Blob && file.progress.uploadStarted === null
            ? runStage(uppy, file, {
                  progressEvent: 'preprocess-progress',
                  completeEvent: 'preprocess-complete',
                  defectReason: 'Unreadable',
                  ...(stage.message === undefined ? {} : { message: stage.message }),
                  execute: Effect.flatMap(stage.run(file, file.data), applyMeta(uppy, file.id)),
              })
            : Effect.void;
const finishFile =
    <M extends Meta, B extends Body, E extends UploadError<M, B>, R>(uppy: Uppy<M, B>, stage: NonNullable<UploadStages<M, B, E, R>['finish']>) =>
    (file: UppyFile<M, B> | undefined) =>
        file?.progress.uploadComplete === true && file.error === undefined
            ? runStage(uppy, file, {
                  progressEvent: 'postprocess-progress',
                  completeEvent: 'postprocess-complete',
                  defectReason: 'Unavailable',
                  ...(stage.message === undefined ? {} : { message: stage.message }),
                  execute: stage.run(file),
              })
            : Effect.void;
const makeProcessor =
    <M extends Meta, B extends Body, R>(uppy: Uppy<M, B>, run: <A, E>(effect: Effect.Effect<A, E, R>) => Promise<A>, concurrency: Types.Concurrency, handle: (file: UppyFile<M, B> | undefined) => Effect.Effect<void, never, R>): Processor =>
    (ids) =>
        run(Effect.forEach(ids, (id) => handle(uppy.getState().files[id]), { concurrency, discard: true }));
const registerProcessor = ([add, remove, processor]: Registration) =>
    Effect.acquireRelease(
        Effect.sync(() => add(processor)),
        () => Effect.sync(() => remove(processor)),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uploader };
