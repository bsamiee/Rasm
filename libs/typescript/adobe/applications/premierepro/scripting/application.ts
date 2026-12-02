import type { Project, premierepro, Sequence } from '@adobe/premierepro';
import { Containment } from '@rasm/object-model/containment.es5';
import { HostError } from '@rasm/object-model/host-object';
import { UxpHost } from '@rasm/uxp/plugin';
import { Array, Context, Effect, Layer, Option, Predicate, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Module = Schema.declare((module: unknown): module is premierepro => Array.every(['Project', 'Exporter', 'EventManager', 'Constants'] satisfies readonly (keyof premierepro)[], (key) => Predicate.hasProperty(module, key)));
const Guided = Schema.Struct({ guid: Schema.Unknown });

// --- [SERVICES] ------------------------------------------------------------------------

class Premiere extends Context.Service<Premiere, premierepro>()('@rasm/premierepro/scripting/application/Premiere') {
    static readonly layer = Layer.effect(Premiere)(UxpHost.require('premierepro', Module));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const snapshot = Effect.gen(function* () {
    const { Project: projects } = yield* Premiere;
    const project = Option.fromNullishOr(yield* Effect.tryPromise({ try: () => projects.getActiveProject(), catch: HostError.refused('active project') }));
    const sequences = yield* Option.match(project, {
        onNone: () => Effect.succeed(Array.empty<Sequence>()),
        onSome: (open) => Effect.tryPromise({ try: () => open.getSequences(), catch: HostError.refused(`sequences of project ${open.name}`) }),
    });
    const containment: Containment = {
        root: { project: Option.getOrUndefined(project) },
        kinds: {
            project: Containment.kind({ property: (root: { readonly project: Project | undefined }) => root.project }),
            sequence: Containment.kind({ items: () => sequences, key: Guided, owner: () => Option.getOrUndefined(project) }),
        },
    };
    return { containment, sequences };
});
const execute = (code: string) => Effect.flatMap(snapshot, ({ containment }) => UxpHost.execute(containment, code));

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Premiere, snapshot };
