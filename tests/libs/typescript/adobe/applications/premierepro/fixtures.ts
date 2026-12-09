import { Specifier } from '@rasm/object-model/specifier';
import { PremierePro } from '@rasm/premierepro/scripting/application';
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
    return {
        sequences,
        exportSequenceFrame,
        run: <A, E, R>(effect: Effect.Effect<A, E, R>) => Effect.sync(() => vi.stubGlobal('require', (id: string): unknown => (id === 'premierepro' ? module : undefined))).pipe(Effect.andThen(Effect.provide(effect, Layer.merge(PremierePro.layer, Path.layer))), Effect.scoped),
    };
};
const requested = Schema.decodeEffect(Specifier.FromString);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Fixture = { FRAME, hosted, requested, WRITTEN };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fixture };
