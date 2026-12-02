import { HostError } from '@rasm/object-model/host-object';
import { Effect, Schema } from 'effect';
import { Illustrator } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const toolbar = {
    current: Illustrator.use(({ app }) => Effect.try({ try: (): unknown => app.getSelectedToolName(), catch: HostError.refused('selected tool') })).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(Schema.NonEmptyString)),
        Effect.map((id) => ({ id, label: id })),
    ),
    select: (id: string) => Illustrator.use(({ app }) => Effect.try({ try: (): unknown => app.selectTool(id), catch: HostError.refused(`tool ${id}`) })),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { toolbar };
