import { HostError } from '@rasm/object-model/host-object';
import { Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/unmatched';
import type { Render } from '@rasm/uxp/requests';
import type { File } from 'adobe:uxp';
import { Array, Effect, Option, Path } from 'effect';
import { Premiere, snapshot } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = Effect.fnUntraced(function* ({ target }: Render, written: Pick<File, 'name' | 'nativePath'>) {
    const [{ Exporter }, { containment, sequences }, path] = yield* Effect.all([Premiere, snapshot, Path.Path]);
    const found = yield* Specifier.locate(containment, target);
    const sequence = yield* Effect.fromOption(
        Array.findFirst(sequences, (held) => held === found),
        () => Unmatched.of({ subject: 'sequence', query: Option.some(target.path) }),
    );
    const [time, { width, height }] = yield* Effect.all([
        Effect.tryPromise({ try: () => sequence.getPlayerPosition(), catch: HostError.refused(`player position of sequence ${sequence.name}`) }),
        Effect.tryPromise({ try: () => sequence.getFrameSize(), catch: HostError.refused(`frame size of sequence ${sequence.name}`) }),
    ]);
    const refused = HostError.refused(`exportSequenceFrame of sequence ${sequence.name} to ${written.nativePath}`);
    yield* Effect.tryPromise({ try: () => Exporter.exportSequenceFrame(sequence, time, written.name, `${path.dirname(written.nativePath)}${path.sep}`, width, height), catch: refused }).pipe(Effect.flatMap((exported) => (exported ? Effect.void : refused())));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { render };
