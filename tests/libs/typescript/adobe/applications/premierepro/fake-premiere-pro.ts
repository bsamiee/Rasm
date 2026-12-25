import { layer } from '@effect/vitest';
import { PremierePro } from '@rasm/premierepro/application';
import { FakeEventTarget } from '@rasm/testing-adobe/fake-event-target';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import { Context, Effect, Layer, Record } from 'effect';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

class Sequence {
    readonly name: string;
    readonly guid: { readonly toString: () => string };
    readonly position: { readonly seconds: number };
    readonly frame: { readonly width: number; readonly height: number };
    readonly events = new FakeEventTarget(['SequenceEvent.SelectionChanged']);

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
    readonly name: string;
    readonly guid: Sequence['guid'];
    readonly sequences: readonly Sequence[];
    readonly bins: string[] = [];
    readonly executed: (string | undefined)[] = [];
    #lock = {};

    constructor(guid: string, sequences: readonly Sequence[]) {
        this.name = `${guid}.prproj`;
        this.guid = { toString: () => guid };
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
        const Constants = {
            ProjectEvent: { OPENED: 'ProjectEvent.Opened', ACTIVATED: 'ProjectEvent.Activated', CLOSED: 'ProjectEvent.Closed' },
            SequenceEvent: { ACTIVATED: 'SequenceEvent.Activated', CLOSED: 'SequenceEvent.Closed', SELECTION_CHANGED: 'SequenceEvent.SelectionChanged' },
            ExportArea: { IN_TO_OUT: 0, FULL: 1, WORK_AREA: 2 },
            ExportType: { IMMEDIATELY: 2, QUEUE_TO_AME: 0 },
        };
        const project = new Project('edit', sequences);
        const other = new Project('trailer', [new Sequence('Teaser', 'c3', 1, { width: 1280, height: 720 })]);
        const files = new Map<string, object>();
        const write = (path: string, content: object) => Promise.resolve(!path.startsWith('/locked/') && files.set(path, content) === files);
        const emitter = new FakeEventTarget([...Record.values(Constants.ProjectEvent), Constants.SequenceEvent.ACTIVATED, Constants.SequenceEvent.CLOSED]);
        const manager = { exportSequenceWithArea: ({ name }: Sequence, type: number, { outputFile, ...options }: { readonly outputFile: string }) => write(outputFile, { sequence: name, type, ...options }) };
        const module = {
            Project: { getActiveProject: (): Promise<unknown> => Promise.resolve(project), getOpenProjects: () => [project, other] },
            Exporter: { exportSequenceFrame: ({ name }: Sequence, { seconds }: Sequence['position'], file: string, folder: string, width: number, height: number) => write(`${folder}${file}`, { sequence: name, seconds, width, height }) },
            EncoderManager: { getManager: () => manager },
            ProjectConverter: {
                exportAsOpenTimelineIO: ({ name }: Sequence, path: string, suppressUI: boolean) => write(path, { sequence: name, format: 'OpenTimelineIO', suppressUI }),
                exportAsFinalCutProXML: ({ name }: Sequence, path: string, suppressUI: boolean) => write(path, { sequence: name, format: 'FinalCutProXML', suppressUI }),
                exportAAF: ({ name }: Sequence, path: string, options: object) => write(path, { sequence: name, format: 'AAF', options }),
            },
            EventManager: {
                addEventListener: ({ events }: Sequence, name: string, listener: EventListener) => {
                    events.addEventListener(name, listener);
                },
                removeEventListener: ({ events }: Sequence, name: string, listener: EventListener) => {
                    events.removeEventListener(name, listener);
                },
                addGlobalEventListener: (name: string, listener: EventListener) => {
                    emitter.addEventListener(name, listener);
                },
                removeGlobalEventListener: (name: string, listener: EventListener) => {
                    emitter.removeEventListener(name, listener);
                },
            },
            Constants,
        };
        vi.stubGlobal('require', fakeRequire({ premierepro: module }));
        return { ...module, project, other, sequences, emitter, files };
    }),
}) {
    static readonly layer: Layer.Layer<PremierePro | FakePremierePro, Layer.Error<typeof PremierePro.layer>> = PremierePro.layer.pipe(Layer.provideMerge(Layer.merge(Layer.effect(this, this.make), fakeUxpHost)));
    static readonly suite = layer(this.layer, { buildPerTest: true });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakePremierePro };
