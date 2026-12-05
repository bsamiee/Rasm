import type { Body, Meta, Processor, State, Uppy, UppyEventMap, UppyFile } from '@uppy/core';
import { Effect, FiberSet, Predicate, type Types } from 'effect';
import { Atom } from 'effect/reactivity';
import { MediaError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type UploadError<M extends Meta, B extends Body> = Parameters<UppyEventMap<M, B>['upload-error']>[1];
interface UploadStages<M extends Meta, B extends Body, R1 = never, R2 = never> {
    readonly prepare?: { readonly run: (file: UppyFile<M, B>, data: Blob) => Effect.Effect<Partial<M>, UploadError<M, B>, R1>; readonly message?: string };
    readonly finish?: { readonly run: (file: UppyFile<M, B>) => Effect.Effect<void, UploadError<M, B>, R2>; readonly message?: string };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const make = <M extends Meta = Meta, B extends Body = Record<string, never>>(create: (get: Atom.AtomContext) => Uppy<M, B>): Atom.Atom<Uppy<M, B>> =>
    Atom.make((get) => {
        const uppy = create(get);
        get.addFinalizer(() => uppy.destroy());
        return uppy;
    });
const select = <M extends Meta, B extends Body, A>(uploader: Atom.Atom<Uppy<M, B>>, project: (state: State<M, B>) => A): Atom.Atom<A> =>
    Atom.make((get) => {
        const current = get(uploader);
        get.addFinalizer(current.store.subscribe((_, next) => get.setSelf(project(next))));
        return project(current.getState());
    });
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
const emitIfPresent = <M extends Meta, B extends Body>(uppy: Uppy<M, B>, fileId: string, emit: () => void) =>
    Effect.sync(() => {
        if (uppy.getState().files[fileId] !== undefined) {
            emit();
        }
    });
const runStage = <M extends Meta, B extends Body, R>(uppy: Uppy<M, B>, file: UppyFile<M, B>, phase: 'preprocess' | 'postprocess', defectReason: 'Unreadable' | 'Unavailable', message: string | undefined, execute: () => Effect.Effect<void, UploadError<M, B>, R>) =>
    Effect.scoped(
        Effect.acquireRelease(
            Effect.sync(() => uppy.emit(`${phase}-progress`, file, { mode: 'indeterminate', ...(message === undefined ? {} : { message }) })),
            () => emitIfPresent(uppy, file.id, () => uppy.emit(`${phase}-complete`, file)),
        ).pipe(
            Effect.andThen(Effect.suspend(() => (uppy.getState().files[file.id] === undefined ? Effect.void : execute()))),
            Effect.catchDefect(MediaError.of(defectReason, file.name)),
            Effect.catch((error) => emitIfPresent(uppy, file.id, () => uppy.emit('upload-error', file, error))),
            Effect.raceFirst(awaitRemoval(uppy, file.id)),
        ),
    );
const prepareFile =
    <M extends Meta, B extends Body, R>(uppy: Uppy<M, B>, stage: NonNullable<UploadStages<M, B, R>['prepare']>) =>
    (file: UppyFile<M, B> | undefined) => {
        if (!(file?.data instanceof Blob) || file.progress.uploadStarted !== null) {
            return Effect.void;
        }
        const { data } = file;
        return runStage(uppy, file, 'preprocess', 'Unreadable', stage.message, () => Effect.flatMap(stage.run(file, data), applyMeta(uppy, file.id)));
    };
const finishFile =
    <M extends Meta, B extends Body, R>(uppy: Uppy<M, B>, stage: NonNullable<UploadStages<M, B, never, R>['finish']>) =>
    (file: UppyFile<M, B> | undefined) =>
        file?.progress.uploadComplete === true && Predicate.isNullish(file.error) ? runStage(uppy, file, 'postprocess', 'Unavailable', stage.message, () => stage.run(file)) : Effect.void;
const attach = <M extends Meta, B extends Body, R>(uppy: Uppy<M, B>, run: <A, E>(effect: Effect.Effect<A, E, R>) => Promise<A>, concurrency: Types.Concurrency, kind: 'Pre' | 'Post', handle: (file: UppyFile<M, B> | undefined) => Effect.Effect<void, never, R>) => {
    const processor: Processor = (ids) => run(Effect.forEach(ids, (id) => handle(uppy.getState().files[id]), { concurrency, discard: true }));
    return Effect.acquireRelease(
        Effect.sync(() => uppy[`add${kind}Processor`](processor)),
        () => Effect.sync(() => uppy[`remove${kind}Processor`](processor)),
    );
};
const process = Effect.fn('Uploader.process')(function* <M extends Meta, B extends Body, R1 = never, R2 = never>(uppy: Uppy<M, B>, { prepare, finish }: UploadStages<M, B, R1, R2>, { concurrency }: { readonly concurrency: Types.Concurrency }) {
    const run = yield* FiberSet.makeRuntimePromise<R1 | R2>();
    if (prepare !== undefined) {
        yield* attach(uppy, run, concurrency, 'Pre', prepareFile(uppy, prepare));
    }
    if (finish !== undefined) {
        yield* attach(uppy, run, concurrency, 'Post', finishFile(uppy, finish));
    }
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Uploader = Object.assign(make, { select, process });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Uploader };
