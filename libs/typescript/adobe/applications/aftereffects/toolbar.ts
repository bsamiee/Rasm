import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Option, Record } from 'effect';
import { AfterEffects } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const toolbar = {
    current: AfterEffects.use(({ app: { project }, tools, ToolType }) => Effect.fromOption(Option.fromUndefinedOr(tools.get(project.toolType)), () => SearchError.of({ subject: 'tool type', query: Option.some(`${project.toolType}`), candidates: Record.keys(ToolType) }))),
    listed: AfterEffects.useSync(({ tools }) => Array.fromIterable(tools.values())),
    select: (id: string) =>
        AfterEffects.use(({ app: { project }, ToolType }) =>
            Effect.fromOption(Record.get(ToolType, id), () => SearchError.of({ subject: 'tool type', query: Option.some(id), candidates: Record.keys(ToolType) })).pipe(
                Effect.flatMap((toolType) => Effect.try({ try: () => Object.assign(project, { toolType } satisfies Partial<typeof project>), catch: ObjectModelError.refused(`tool type ${id}`) })),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { toolbar };
