import { HostError } from '@rasm/object-model/host-object';
import type { UxpPlugin } from '@rasm/uxp/plugin';
import type { Event } from 'adobe:indesign';
import { Array, Effect, Option, Result, Stream, String, Struct } from 'effect';
import { type DefaultTreeAdapterMap, defaultTreeAdapter, html, parseFragment } from 'parse5';
import { events } from '#/events/listeners';
import { InDesign } from '#/scripting/application';
import { write } from '#/scripting/properties';

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderText = (markup: string) => {
    const rendered = (node: DefaultTreeAdapterMap['childNode']): string =>
        Option.match(Option.liftPredicate(node, defaultTreeAdapter.isElementNode), {
            onNone: () => (defaultTreeAdapter.isTextNode(node) ? node.value : ''),
            onSome: ({ tagName, childNodes }) => (html.getTagID(tagName) === html.TAG_ID.BR ? '\n' : childNodes.map(rendered).join('')),
        });
    const lines = parseFragment(markup).childNodes.map(rendered).join('').split('\n');
    return Option.liftPredicate(
        lines
            .map((line) => line.replaceAll(/\s+/gu, ' ').trim())
            .join('\n')
            .trim(),
        String.isNonEmpty,
    );
};
const toolbar = {
    current: InDesign.use(({ app: { toolBoxTools } }) => Effect.try({ try: () => ({ id: toolBoxTools.currentTool.toString(), label: toolBoxTools.currentToolName, ...Option.getOrUndefined(Option.map(renderText(toolBoxTools.currentToolHint), (help) => ({ help }))) }), catch: HostError.refused('current tool') })),
    listed: InDesign.useSync(({ UITools, members }) => Array.filterMap(members('UITools'), (tool) => (UITools.NONE.equals(tool) ? Result.failVoid : Result.succeed({ id: tool.toString(), label: tool.toString() })))),
    select: (id: string) => InDesign.use(({ app }) => Effect.flatten(write(app.toolBoxTools, { currentTool: id }))),
    changes: Stream.merge<Event, HostError, InDesign | UxpPlugin, Event, HostError, InDesign | UxpPlugin>(
        events(({ app, ToolBox }) => [app.toolBoxTools, [ToolBox.AFTER_ATTRIBUTE_CHANGED]]),
        events(({ app, Application, Document, PageItem }) => [app, [Application.AFTER_CONTEXT_CHANGED, Document.AFTER_IMPORT, PageItem.AFTER_PLACE]]),
    ),
    pointer: Effect.flatMap(Effect.option(InDesign.current), (document) =>
        Effect.try({
            try: () => ({ holding: Option.match(Option.filter(Option.map(document, Struct.get('placeGuns')), Struct.get('loaded')), { onNone: Array.empty<string>, onSome: ({ pageItems }) => Array.map(pageItems.everyItem().getElements(), (item) => item.toSpecifier()) }) }),
            catch: HostError.refused('place gun'),
        }),
    ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { toolbar };
