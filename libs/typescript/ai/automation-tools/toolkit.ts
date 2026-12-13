import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Cli } from '@rasm/mcp/cli.node';
import { Server } from '@rasm/mcp/server';
import { Context, Effect, Layer, Option } from 'effect';
import { Toolkit } from 'effect/ai';
import { InterfaceIndex } from '#/handle/interface-index';
import { Notices } from '#/handle/notices';
import { Act } from '#/handlers/act';
import { Applications } from '#/handlers/applications';
import { Diagnostics } from '#/handlers/diagnostics';
import { ExecuteScript } from '#/handlers/execute-script';
import { Inspect } from '#/handlers/inspect';
import { View } from '#/handlers/view';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Handle = Context.Service.Identifier<typeof Server.Handle>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEAMS = { script: ExecuteScript.Script, render: View.Render, logs: Diagnostics.Logs, source: InterfaceIndex.Source } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const bind = <P, A, E, R>(run: (given: P) => Effect.Effect<A, E, R | Handle>) => Effect.map(Effect.context<R>(), (built) => (given: P) => Effect.updateContext(run(given), (request: Context.Context<Handle>) => Context.merge(built, request)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const tools = Toolkit.make(Tools.applications, Tools.view, Tools.inspect, Tools.clipboard, Tools.act, Tools.execute_script, Tools.diagnostics);
const rendering = Toolkit.make(Tools.applications, Tools.viewWithObject, Tools.inspect, Tools.clipboard, Tools.act, Tools.execute_script, Tools.diagnostics);
const handlers = Effect.all({
    applications: bind(Applications.run),
    view: bind(View.run),
    inspect: bind(Inspect.run),
    clipboard: bind(Inspect.clipboard),
    act: bind(Act.run),
    execute_script: bind(ExecuteScript.run),
    diagnostics: bind(Diagnostics.run),
});
const AutomationTools = {
    settings: [View.Side] as const,
    layer: ({ descriptions = {}, ...seams }: { readonly descriptions?: Readonly<Partial<Record<Exclude<keyof (typeof tools)['tools'], typeof Tools.execute_script.name>, string>>> } & { readonly [Name in keyof typeof SEAMS]?: Context.Service.Shape<(typeof SEAMS)[Name]> } = {}) => {
        const options = { descriptions: { ...descriptions, [Tools.execute_script.name]: (seams.script ?? ExecuteScript.Script.defaultValue()).description }, alwaysLoad: [Tools.applications.name, Tools.view.name, Tools.inspect.name, Tools.act.name] };
        return Layer.merge(seams.render === undefined ? Layer.provide(Server.toolkit(tools, options), tools.toLayer(handlers)) : Layer.provide(Server.toolkit(rendering, options), rendering.toLayer(handlers)), Notices.layer).pipe(
            Layer.provide(Target.layer),
            Layer.provide(
                Layer.succeedContext(
                    Context.empty().pipe(
                        Context.addOrOmit(SEAMS.script, Option.fromUndefinedOr(seams.script)),
                        Context.addOrOmit(SEAMS.render, Option.fromUndefinedOr(seams.render)),
                        Context.addOrOmit(SEAMS.logs, Option.fromUndefinedOr(seams.logs)),
                        Context.addOrOmit(SEAMS.source, Option.fromUndefinedOr(seams.source)),
                    ),
                ),
            ),
            Layer.provide(Layer.unwrap(Cli.useSync(({ state }) => InterfaceMap.layer(state)))),
        );
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationTools };
