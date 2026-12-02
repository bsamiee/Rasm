import { Premiere } from '@rasm/premierepro/scripting/application';
import { Render } from '@rasm/uxp/requests';
import { Effect, Layer, Path, Schema } from 'effect';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FRAME = { width: 1920, height: 1080 } as const;
const WRITTEN = { name: 'rendered.png', nativePath: '/private/var/folders/plugin-temp/rendered.png' } as const;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const hosted = (answer: boolean) => {
    const sequences = [new Sequence('Assembly', 'a1', 2), new Sequence('Final', 'b2', 5)] as const;
    const exportSequenceFrame = vi.fn<(...args: readonly unknown[]) => Promise<boolean>>(() => Promise.resolve(answer));
    const module = { Project: { getActiveProject: () => Promise.resolve(new Project(sequences)) }, Exporter: { exportSequenceFrame }, EventManager: {}, Constants: {} };
    const required = (id: string): unknown => (id === 'premierepro' ? module : undefined);
    return {
        sequences,
        exportSequenceFrame,
        run: <A, E, R>(effect: Effect.Effect<A, E, R>) =>
            Effect.acquireRelease(
                Effect.sync(() => vi.stubGlobal('require', required)),
                () => Effect.sync(() => vi.unstubAllGlobals()),
            ).pipe(Effect.andThen(Effect.provide(effect, Layer.merge(Premiere.layer, Path.layer))), Effect.scoped),
    };
};
const requested = (target: string) => Schema.decodeEffect(Render)({ target });

// --- [EXPORTS] -------------------------------------------------------------------------

export { FRAME, hosted, requested, WRITTEN };
