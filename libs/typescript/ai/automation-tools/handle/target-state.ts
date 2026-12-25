import { Instance } from '@rasm/macos-automation/application/instance';
import { omitDefault } from '@rasm/macos-automation/omit-default';
import { Array, Context, Data, Equal, HashMap, HashSet, Option, Record, Schema, SchemaTransformation } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Id = Instance['instance'];
type Hold = Data.TaggedEnum<{ Using: { readonly instance: Id }; Launching: { readonly instance: Id; readonly name: string }; Quitting: { readonly instance: Id } }>;

const Hold = Data.taggedEnum<Hold>();
const InstanceBundle = Schema.Struct({ instance: Instance.fields.instance, bundle: Schema.String });

class TargetState extends Data.Class<{
    readonly held: Option.Option<typeof InstanceBundle.Type>;
    readonly named: Option.Option<string>;
    readonly attached: HashSet.HashSet<string>;
    readonly seen: HashMap.HashMap<Id, string>;
    readonly departed: HashMap.HashMap<Id, string>;
    readonly holds: readonly Hold[];
    readonly opened: HashSet.HashSet<Id>;
}> {
    static readonly empty = new TargetState({ held: Option.none(), named: Option.none(), attached: HashSet.empty(), seen: HashMap.empty(), departed: HashMap.empty(), holds: [], opened: HashSet.empty() });
    static readonly Hold = Hold;
    static readonly Handle = Context.Reference<TargetState>('@rasm/automation-tools/target/Target', { defaultValue: () => TargetState.empty });
    static readonly Stored = Schema.Struct({
        held: Schema.OptionFromOptionalKey(InstanceBundle),
        named: Schema.OptionFromOptionalKey(Schema.String),
        attached: Schema.Array(Schema.String),
        seen: Schema.Array(InstanceBundle),
        departed: omitDefault(Schema.Array(InstanceBundle), []),
        opened: Schema.Array(Instance.fields.instance),
    }).pipe(
        Schema.decodeTo(
            Schema.instanceOf(TargetState),
            SchemaTransformation.transform({
                decode: ({ attached, seen, departed, opened, ...aimed }) => new TargetState({ ...aimed, attached: HashSet.fromIterable(attached), seen: fromBundles(seen), departed: fromBundles(departed), holds: [], opened: HashSet.fromIterable(opened) }),
                encode: ({ held, named, attached, seen, departed, opened }) => ({ held, named, attached: Array.fromIterable(attached), seen: toBundles(seen), departed: toBundles(departed), opened: Array.fromIterable(opened) }),
            }),
        ),
    );

    // --- [READS]

    get known() {
        return Option.match(this.held, { onNone: () => this.seen, onSome: ({ instance, bundle }) => HashMap.set(this.seen, instance, bundle) });
    }

    get holding() {
        return HashSet.fromIterable([...Option.toArray(this.held), ...this.holds].map(({ instance }) => instance));
    }

    targets(instance: Id) {
        return Option.exists(this.held, (held) => held.instance === instance);
    }

    attaches({ instance, url }: { readonly instance: Id; readonly url?: URL | undefined }) {
        const bundle = Option.firstSomeOf([Option.fromUndefinedOr(url?.href), HashMap.get(this.seen, instance), HashMap.get(this.departed, instance)]);
        return HashSet.has(this.holding, instance) || Option.exists(bundle, (href) => HashSet.has(this.attached, href));
    }

    quitting(instance: Id) {
        return this.holds.some(Equal.equals(Hold.Quitting({ instance })));
    }

    bundleOf(given: string) {
        return Option.flatMap(decodeInstance(given), (instance) => Option.firstSomeOf([HashMap.get(this.known, instance), HashMap.get(this.departed, instance)]));
    }

    matching(rows: readonly Instance[]) {
        return Instance.forApplication(rows, (each) => this.attaches(each));
    }

    // --- [TRANSITIONS]

    with(change: Partial<Pick<TargetState, 'held' | 'named' | 'attached' | 'seen' | 'holds' | 'opened'>>) {
        const next = new TargetState({ ...this, ...change });
        return change.seen === undefined ? next : new TargetState({ ...next, departed: HashMap.removeMany(HashMap.union(this.departed, this.known), HashMap.keys(next.seen)) });
    }

    attach(bundle: string, rows: readonly Instance[]) {
        const next = this.with({ attached: HashSet.add(this.attached, bundle) });
        return next.with({ seen: bundlesOf(Record.values(Instance.running(rows)).filter((row) => next.attaches(row))) });
    }

    listed({ appeared, disappeared }: { readonly appeared: readonly Instance[]; readonly disappeared: Iterable<Id> }) {
        return this.with({ seen: HashMap.union(HashMap.removeMany(this.seen, disappeared), bundlesOf(appeared.filter((row) => this.attaches(row)))) });
    }

    without(gone: Iterable<Id>) {
        const left = HashSet.fromIterable(gone);
        const [ended, held] = Option.match(this.held, { onNone: () => [Option.none(), this.held] as const, onSome: ({ instance, bundle }) => (HashSet.has(left, instance) ? ([Option.some(bundle), Option.none()] as const) : ([Option.none(), this.held] as const)) });
        return this.with({ held, named: Option.orElse(ended, () => this.named), seen: HashMap.removeMany(this.seen, left), holds: this.holds.filter(({ instance }) => !HashSet.has(left, instance)), opened: HashSet.difference(this.opened, left) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInstance = Schema.decodeOption(Instance.fields.instance);
const bundlesOf = (rows: readonly Instance[]) => HashMap.fromIterable(rows.map(({ instance, url }) => [instance, url.href] as const));
const fromBundles = (listed: readonly (typeof InstanceBundle.Type)[]) => HashMap.fromIterable(listed.map(({ instance, bundle }) => [instance, bundle] as const));
const toBundles = (held: HashMap.HashMap<Id, string>) => HashMap.toEntries(held).map(([instance, bundle]) => ({ instance, bundle }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TargetState };
