import { ObjectModelError } from '@rasm/object-model/errors';
import type { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import type { File } from 'adobe:uxp';
import { Array, Effect, Option, Path } from 'effect';
import { PremierePro } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = Effect.fnUntraced(function* (target: Specifier, written: Pick<File, 'name' | 'nativePath'>) {
    const [{ Exporter }, { containment, sequences }, path] = yield* Effect.all([PremierePro, PremierePro.snapshot, Path.Path]);
    const found = yield* containment.resolve(target);
    const sequence = yield* Effect.fromOption(
        Array.findFirst(sequences, (held) => held === found),
        () => SearchError.of({ subject: 'sequence', query: Option.some(target.path) }),
    );
    const [time, { width, height }] = yield* Effect.all([
        Effect.tryPromise({ try: () => sequence.getPlayerPosition(), catch: ObjectModelError.refused(`player position of sequence ${sequence.name}`) }),
        Effect.tryPromise({ try: () => sequence.getFrameSize(), catch: ObjectModelError.refused(`frame size of sequence ${sequence.name}`) }),
    ]);
    const refused = ObjectModelError.refused(`exportSequenceFrame of sequence ${sequence.name} to ${written.nativePath}`);
    yield* Effect.tryPromise({ try: () => Exporter.exportSequenceFrame(sequence, time, written.name, `${path.dirname(written.nativePath)}${path.sep}`, width, height), catch: refused }).pipe(
        Effect.filterOrFail(
            (exported) => exported,
            () => refused(),
        ),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { render };
