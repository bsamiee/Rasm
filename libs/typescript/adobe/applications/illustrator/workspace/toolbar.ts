import { ObjectModelError } from '@rasm/object-model/errors';
import { Effect, Schema } from 'effect';
import { Illustrator } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const toolbar = {
    current: Illustrator.use(({ app }) => Effect.try({ try: (): unknown => app.getSelectedToolName(), catch: ObjectModelError.refused('selected tool') })).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(Schema.NonEmptyString)),
        Effect.map((id) => ({ id, label: id })),
    ),
    select: (id: string) => Illustrator.use(({ app }) => Effect.try({ try: (): unknown => app.selectTool(id), catch: ObjectModelError.refused(`tool ${id}`) })),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { toolbar };
