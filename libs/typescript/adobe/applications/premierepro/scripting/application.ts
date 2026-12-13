import type { Project, premierepro, Sequence } from '@adobe/premierepro';
import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { UxpHost } from '@rasm/uxp/host';
import { Array, Context, Effect, Layer, Option, Predicate, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Module = Schema.declare((module: unknown): module is premierepro => Array.every(['Project', 'Exporter', 'EventManager', 'Constants'] satisfies readonly (keyof premierepro)[], (key) => Predicate.hasProperty(module, key)));
const Guided = Schema.Struct({ guid: Schema.Unknown });

// --- [SERVICES] ------------------------------------------------------------------------

class PremierePro extends Context.Service<PremierePro, premierepro>()('@rasm/premierepro/scripting/application/PremierePro') {
    static readonly snapshot = Effect.gen(function* () {
        const { Project: projects } = yield* PremierePro;
        const project = Option.fromNullishOr(yield* Effect.tryPromise({ try: () => projects.getActiveProject(), catch: ObjectModelError.refused('active project') }));
        const sequences = yield* Option.match(project, {
            onNone: () => Effect.succeed(Array.empty<Sequence>()),
            onSome: (open) => Effect.tryPromise({ try: () => open.getSequences(), catch: ObjectModelError.refused(`sequences of project ${open.name}`) }),
        });
        const containment = new Containment(
            { project: Option.getOrUndefined(project) },
            {
                project: Containment.kind({ property: (root: { readonly project: Project | undefined }) => root.project }),
                sequence: Containment.kind({ items: () => sequences, key: Guided, owner: () => Option.getOrUndefined(project) }),
            },
        );
        return { containment, sequences };
    });
    static readonly execute = (code: string) => Effect.flatMap(PremierePro.snapshot, ({ containment }) => UxpHost.execute(containment, code));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const premiereProLayer = Layer.effect(PremierePro)(UxpHost.require('premierepro', Module));

// --- [EXPORTS] -------------------------------------------------------------------------

export { PremierePro, premiereProLayer };
