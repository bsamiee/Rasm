import { Instance } from '@rasm/macos-automation/application/instance';
import type { Instances } from '@rasm/macos-automation/application/instances';
import { Array, Context, Effect, Equal, HashMap, HashSet, Option, Result, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Id = Instance['instance'];

const Id = Instance.fields.instance;
const Bundles = Schema.HashMap(Id, Schema.String);
const InstanceLease = Schema.TaggedUnion({ using: { instance: Id }, launching: { instance: Id, name: Schema.String }, quitting: { instance: Id } });

class TargetState extends Schema.Class<TargetState, { readonly brand: unique symbol }>('@rasm/automation-tools/target-state/TargetState')({
    target: Schema.OptionFromOptionalKey(Schema.Struct({ instance: Id, bundle: Schema.String })),
    named: Schema.OptionFromOptionalKey(Schema.String),
    attached: Schema.HashSet(Schema.String),
    seen: Bundles,
    departed: Bundles,
    leases: Schema.Array(InstanceLease).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]), { encodingStrategy: 'omit' })),
    opened: Schema.HashSet(Id),
}) {
    static readonly InstanceLease = InstanceLease;
    static readonly Current = Context.Reference<TargetState>('@rasm/automation-tools/target-state/Current', { defaultValue: () => new TargetState({ target: Option.none(), named: Option.none(), attached: HashSet.empty(), seen: HashMap.empty(), departed: HashMap.empty(), leases: [], opened: HashSet.empty() }) });

    // --- [READS]

    get known() {
        return Option.match(this.target, { onNone: () => this.seen, onSome: ({ instance, bundle }) => HashMap.set(this.seen, instance, bundle) });
    }

    get leased() {
        return HashSet.fromIterable([...Option.toArray(this.target), ...this.leases].map(({ instance }) => instance));
    }

    isTarget(instance: Id) {
        return Option.exists(this.target, (target) => target.instance === instance);
    }

    isAttached({ instance, url }: { readonly instance: Id; readonly url?: URL | undefined }) {
        const bundle = Option.firstSomeOf([Option.fromUndefinedOr(url?.href), HashMap.get(this.seen, instance), HashMap.get(this.departed, instance)]);
        return HashSet.has(this.leased, instance) || Option.exists(bundle, (href) => HashSet.has(this.attached, href));
    }

    isQuitting(instance: Id) {
        return this.leases.some(Equal.equals(InstanceLease.cases.quitting.make({ instance })));
    }

    bundleOf(given: string) {
        return Option.flatMap(decodeInstance(given), (instance) => Option.firstSomeOf([HashMap.get(this.known, instance), HashMap.get(this.departed, instance)]));
    }

    matching(instances: Instances, application: Pick<Instance, 'url' | 'identifier'>) {
        const { here, elsewhere } = instances.of(application);
        const [attached, foreign] = Array.partition(elsewhere, (each) => (this.isAttached(each) ? Result.succeed(each) : Result.fail(each)));
        return { matched: Array.isReadonlyArrayNonEmpty(here) ? here : attached, foreign };
    }

    // --- [TRANSITIONS]

    with(change: Partial<Pick<TargetState, 'target' | 'named' | 'attached' | 'seen' | 'leases' | 'opened'>>) {
        const next = new TargetState({ ...this, ...change });
        return change.seen === undefined ? next : new TargetState({ ...next, departed: HashMap.removeMany(HashMap.union(this.departed, this.known), HashMap.keys(next.seen)) });
    }

    release(taken: TargetState['leases']) {
        const leases = taken.reduce((left, each) => Option.match(Array.findFirstIndex(left, Equal.equals(each)), { onNone: () => left, onSome: (at) => Array.remove(left, at) }), this.leases);
        return this.with({ leases });
    }

    attach(bundle: string, instances: Instances) {
        const next = this.with({ attached: HashSet.add(this.attached, bundle) });
        return next.with({ seen: bundlesOf(instances.running.filter((row) => next.isAttached(row))) });
    }

    listed({ appeared, disappeared }: { readonly appeared: readonly Instance[]; readonly disappeared: readonly Instance[] }) {
        const left = disappeared.map(({ instance }) => instance);
        return this.with({ seen: HashMap.union(HashMap.removeMany(this.seen, left), bundlesOf(appeared.filter((row) => this.isAttached(row)))) });
    }

    without(gone: Iterable<Id>) {
        const left = HashSet.fromIterable(gone);
        const ended = Option.filter(this.target, ({ instance }) => HashSet.has(left, instance));
        return this.with({
            target: Option.isSome(ended) ? Option.none() : this.target,
            named: Option.firstSomeOf([Option.map(ended, ({ bundle }) => bundle), this.named]),
            seen: HashMap.removeMany(this.seen, left),
            leases: this.leases.filter(({ instance }) => !HashSet.has(left, instance)),
            opened: HashSet.difference(this.opened, left),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInstance = Schema.decodeOption(Id);
const bundlesOf = (rows: readonly Instance[]) => HashMap.fromIterable(rows.map(({ instance, url }) => [instance, url.href] as const));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TargetState };
