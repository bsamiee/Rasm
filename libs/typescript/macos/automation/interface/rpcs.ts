import { Schema } from 'effect';
import { Rpc, RpcGroup } from 'effect/rpc';
import { Action } from '#/action';
import { AutomationError } from '#/errors';
import { InterfaceDescription } from '#/interface/description';

// --- [COMPOSITION] ---------------------------------------------------------------------

class InterfaceRpcs extends RpcGroup.make(
    Rpc.make('describe', { payload: { within: Schema.optionalKey(InterfaceDescription.LocatorPath) }, success: InterfaceDescription, error: AutomationError.Thrown }),
    Rpc.make('operate', { payload: InterfaceDescription.Operation, success: Schema.Union([Action.Route.cases.source, Schema.Void]), error: AutomationError.Thrown }),
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceRpcs };
