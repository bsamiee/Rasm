import { Instance } from '@rasm/macos-automation/application/instance';
import type { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import type { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { Array, Match, Option, Predicate, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Id = Instance['instance'];
type Reference = readonly [instance: Id, ref: number];
type Keys<A> = A extends unknown ? keyof A : never;

// --- [VALUES] --------------------------------------------------------------------------

const NUMBERED = ['ref', 'opens', 'alternate', 'disclosedBy', 'default', 'cancel', 'close', 'windowButtons', 'container', 'control', 'in', 'openedContainer'] as const satisfies readonly (Keys<InterfaceElement> | Keys<InstanceEvent['change']> | 'in' | 'openedContainer')[];

// --- [OPERATIONS] ----------------------------------------------------------------------

const isInstance = Schema.is(Instance.fields.instance);
const isNested = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isObjectOrArray(value) && !Predicate.isError(value) && !ArrayBuffer.isView(value);

const references = (value: unknown, owner: Option.Option<Id>): readonly Reference[] =>
    Match.value(value).pipe(
        Match.when(isNested, (fields) => {
            const instance = Option.orElse(Array.findFirst([fields['instance'], fields['target']], isInstance), () => owner);
            const direct = Record.toEntries(fields).flatMap(([key, each]) => (Array.contains<string>(NUMBERED, key) || (key === 'id' && fields['_tag'] === 'element') ? Array.ensure(each).filter(Predicate.isNumber) : []));
            return [...Option.toArray(instance).flatMap((id) => direct.map((ref): Reference => [id, ref])), ...Record.values(fields).flatMap((each) => references(each, instance))];
        }),
        Match.orElse(() => []),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { references };
