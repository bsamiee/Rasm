import { layer } from '@effect/vitest';
import { PremierePro } from '@rasm/premierepro/application';
import { HostEmitter } from '@rasm/testing-adobe/host-emitter';
import { hostRequire } from '@rasm/testing-adobe/host-require';
import { Context, Effect, Layer, Path, Record } from 'effect';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

class Sequence {
    readonly name: string;
    readonly guid: { readonly toString: () => string };
    readonly position: { readonly seconds: number };
    readonly frame: { readonly width: number; readonly height: number };

    constructor(name: string, guid: string, seconds: number, frame: Sequence['frame']) {
        this.name = name;
        this.guid = { toString: () => guid };
        this.position = { seconds };
        this.frame = frame;
    }

    getPlayerPosition() {
        return Promise.resolve(this.position);
    }

    getFrameSize() {
        return Promise.resolve(this.frame);
    }
}

class Project {
    readonly name = 'Edit.prproj';
    readonly sequences: readonly Sequence[];
    readonly bins: string[] = [];
    readonly executed: (string | undefined)[] = [];
    #lock = {};

    constructor(sequences: readonly Sequence[]) {
        this.sequences = sequences;
    }

    getSequences() {
        return Promise.resolve(this.sequences);
    }

    getRootItem() {
        return Promise.resolve({ createBinAction: (name: string) => this.makeAction(name) });
    }

    makeAction(name: string) {
        return { name, lock: this.#lock };
    }

    lockedAccess(work: () => void) {
        this.#lock = {};
        work();
        return true;
    }

    executeTransaction(fill: (compound: { readonly addAction: (action: { readonly name: string; readonly lock: object }) => boolean }) => void, undo?: string) {
        fill({ addAction: ({ name, lock }) => lock === this.#lock && this.bins.push(name) > 0 });
        this.executed.push(undo);
        return true;
    }
}

class FakePremierePro extends Context.Service<FakePremierePro>()('@rasm/test-premierepro/fake-premiere-pro/FakePremierePro', {
    make: Effect.sync(() => {
        const sequences = [new Sequence('Assembly', 'a1', 2, { width: 1920, height: 1080 }), new Sequence('Final', 'b2', 5, { width: 1080, height: 1920 })] as const;
        const Constants = { ProjectEvent: { OPENED: 'ProjectEvent.Opened', ACTIVATED: 'ProjectEvent.Activated', CLOSED: 'ProjectEvent.Closed' }, SequenceEvent: { ACTIVATED: 'SequenceEvent.Activated', CLOSED: 'SequenceEvent.Closed' } };
        const project = new Project(sequences);
        const emitter = new HostEmitter([...Record.values(Constants.ProjectEvent), ...Record.values(Constants.SequenceEvent)]);
        const module = {
            Project: { getActiveProject: (): Promise<unknown> => Promise.resolve(project) },
            Exporter: { exportSequenceFrame: vi.fn<(...args: readonly unknown[]) => Promise<boolean>>(() => Promise.resolve(true)) },
            EventManager: {
                addGlobalEventListener: (name: string, listener: EventListener) => {
                    emitter.addEventListener(name, listener);
                },
                removeGlobalEventListener: (name: string, listener: EventListener) => {
                    emitter.removeEventListener(name, listener);
                },
            },
            Constants,
        };
        vi.stubGlobal('require', hostRequire({ premierepro: module }));
        return { ...module, project, sequences, emitter };
    }),
}) {
    static readonly suite = layer(Layer.effect(PremierePro, PremierePro.make).pipe(Layer.merge(Path.layer), Layer.provideMerge(Layer.effect(this, this.make))), { buildPerTest: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakePremierePro };
