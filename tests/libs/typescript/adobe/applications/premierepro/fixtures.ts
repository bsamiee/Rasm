import { Specifier } from '@rasm/object-model/specifier';
import { PremierePro } from '@rasm/premierepro/scripting/application';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { Deferred, Effect, Function, Layer, Path, Record } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FRAME = { width: 1920, height: 1080 } as const;

const Constants = {
    ProjectEvent: { OPENED: 'projectOpened', ACTIVATED: 'projectActivated', CLOSED: 'projectClosed' },
    SequenceEvent: { ACTIVATED: 'sequenceActivated', CLOSED: 'sequenceClosed' },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class Guid {
    readonly #text: string;

    constructor(text: string) {
        this.#text = text;
    }

    toString(): string {
        return this.#text;
    }
}
class Sequence {
    readonly name: string;
    readonly guid: Guid;
    readonly position: { readonly seconds: number };
    readonly frame = FRAME;

    constructor(name: string, guid: string, seconds: number) {
        this.name = name;
        this.guid = new Guid(guid);
        this.position = { seconds };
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

    constructor(sequences: readonly Sequence[]) {
        this.sequences = sequences;
    }

    getSequences() {
        return Promise.resolve(this.sequences);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Fixture = {
    FRAME,
    hosted: (
        answer: boolean,
        options: {
            readonly activeProject?: () => Promise<unknown>;
            readonly beforeListen?: (name: string | number) => void;
            readonly constants?: {
                readonly ProjectEvent: Record<keyof typeof Constants.ProjectEvent, string | number>;
                readonly SequenceEvent: Record<keyof typeof Constants.SequenceEvent, string | number>;
            };
        } = {},
    ) => {
        const sequences = [new Sequence('Assembly', 'a1', 2), new Sequence('Final', 'b2', 5)] as const;
        const project = new Project(sequences);
        const exportSequenceFrame = vi.fn<(...args: readonly unknown[]) => Promise<boolean>>(Function.constant(Promise.resolve(answer)));
        const ready = Deferred.makeUnsafe<void>();
        const constants = options.constants ?? Constants;
        const names = [...Record.values(constants.ProjectEvent), ...Record.values(constants.SequenceEvent)];
        const emitter: EventTarget & { readonly listenerCount: (name?: string) => number } = UxpHostFixture.makeEmitter({
            onAdd: () => {
                if (names.every((name) => emitter.listenerCount(String(name)) > 0)) {
                    Deferred.doneUnsafe(ready, Effect.void);
                }
            },
        });
        const EventManager = {
            addGlobalEventListener: vi.fn((name: string | number, listener: EventListener) => {
                options.beforeListen?.(name);
                emitter.addEventListener(String(name), listener);
            }),
            removeGlobalEventListener: vi.fn((name: string | number, listener: EventListener) => emitter.removeEventListener(String(name), listener)),
        };
        const getActiveProject = options.activeProject ?? (() => Promise.resolve(project));
        const module = { Project: { getActiveProject }, Exporter: { exportSequenceFrame }, EventManager, Constants: constants };
        return {
            sequences,
            exportSequenceFrame,
            emitter,
            ready: Deferred.await(ready),
            listeners: EventManager,
            run: <A, E, R>(effect: Effect.Effect<A, E, R>) => effect.pipe(Effect.provide(PremierePro.make.pipe(Layer.effect(PremierePro), Layer.merge(Path.layer))), UxpHostFixture.withHostRequire({ premierepro: module })),
        };
    },
    requested: Specifier.parse,
    WRITTEN: { name: 'rendered.png', nativePath: '/private/var/folders/plugin-temp/rendered.png' } as const,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fixture };
