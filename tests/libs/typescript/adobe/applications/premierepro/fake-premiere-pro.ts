import { PremierePro } from '@rasm/premierepro/scripting/application';
import { HostEmitter } from '@rasm/testing/adobe/host-emitter';
import { hostRequire } from '@rasm/testing/adobe/host-require';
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

class FakePremierePro extends Context.Service<FakePremierePro>()('@rasm/test-premierepro/fake-premiere-pro/FakePremierePro', {
    make: Effect.sync(() => {
        const sequences = [new Sequence('Assembly', 'a1', 2, { width: 1920, height: 1080 }), new Sequence('Final', 'b2', 5, { width: 1080, height: 1920 })] as const;
        const Constants = { ProjectEvent: { OPENED: 'projectOpened', ACTIVATED: 'projectActivated', CLOSED: 'projectClosed' }, SequenceEvent: { ACTIVATED: 47, CLOSED: 53 } };
        const emitter = new HostEmitter([...Record.values(Constants.ProjectEvent), ...Record.values(Constants.SequenceEvent).map(String)]);
        const module = {
            Project: { getActiveProject: (): Promise<unknown> => Promise.resolve({ name: 'Edit.prproj', getSequences: () => Promise.resolve(sequences) }) },
            Exporter: { exportSequenceFrame: vi.fn<(...args: readonly unknown[]) => Promise<boolean>>(() => Promise.resolve(true)) },
            EventManager: {
                addGlobalEventListener: (name: string | number, listener: EventListener) => {
                    emitter.addEventListener(String(name), listener);
                },
                removeGlobalEventListener: (name: string | number, listener: EventListener) => {
                    emitter.removeEventListener(String(name), listener);
                },
            },
            Constants,
        };
        vi.stubGlobal('require', hostRequire({ premierepro: module }));
        return { ...module, sequences, emitter };
    }),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const premiereProTestLayer = Layer.effect(PremierePro, PremierePro.make).pipe(Layer.merge(Path.layer), Layer.provideMerge(Layer.effect(FakePremierePro, FakePremierePro.make)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakePremierePro, premiereProTestLayer };
