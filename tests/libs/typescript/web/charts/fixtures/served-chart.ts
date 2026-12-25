import { Effect } from 'effect';
import type { Component } from 'effect/ui';
import { type Html, HtmlHydrate, HtmlServer } from 'effect/ui/html';
import type { Case } from 'effect/ui/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const servedChart = <Name extends string, Props, Model, Message>({ name, component, props }: Case.Case<Component.Component<Name, Props, Model, Message, never, never, Html.Elements>>) => {
    const given = Effect.isEffect(props) ? Effect.die(name) : Effect.succeed(props);
    return { name, rendered: HtmlServer.renderToHtml(component, given), adopt: (container: Element, state: HtmlServer.Rendered<unknown>['state']) => HtmlHydrate.hydrateEffect(component, given, container, state) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { servedChart };
