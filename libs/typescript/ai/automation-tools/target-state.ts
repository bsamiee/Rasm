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
    lastBundle: Schema.OptionFromOptionalKey(Schema.String),
    attached: Schema.HashSet(Schema.String),
    bundleByInstance: Bundles,
    departed: Bundles,
    leases: Schema.Array(InstanceLease).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]), { encodingStrategy: 'omit' })),
    opened: Schema.HashSet(Id),
}) {
    static readonly Current = Context.Reference<TargetState>('@rasm/automation-tools/target-state/Current', {
        defaultValue: () => new TargetState({ target: Option.none(), lastBundle: Option.none(), attached: HashSet.empty(), bundleByInstance: HashMap.empty(), departed: HashMap.empty(), leases: [], opened: HashSet.empty() }),
    });

    // --- [READS]

    get bundleByKnownInstance() {
        return Option.match(this.target, { onNone: () => this.bundleByInstance, onSome: ({ instance, bundle }) => HashMap.set(this.bundleByInstance, instance, bundle) });
    }

    get leased() {
        return HashSet.fromIterable([...Option.toArray(this.target), ...this.leases].map(({ instance }) => instance));
    }

    isTarget(instance: Id) {
        return Option.exists(this.target, (target) => target.instance === instance);
    }

    isAttached({ instance, url }: { readonly instance: Id; readonly url?: URL | undefined }) {
        const bundle = Option.firstSomeOf([Option.fromUndefinedOr(url?.href), HashMap.get(this.bundleByInstance, instance), HashMap.get(this.departed, instance)]);
        return HashSet.has(this.leased, instance) || Option.exists(bundle, (href) => HashSet.has(this.attached, href));
    }

    hasLease(tag: TargetState['leases'][number]['_tag'], instance: Id) {
        return this.leases.some((lease) => lease._tag === tag && lease.instance === instance);
    }

    bundleOf(query: string) {
        return Option.flatMap(decodeInstance(query), (instance) => Option.firstSomeOf([HashMap.get(this.bundleByKnownInstance, instance), HashMap.get(this.departed, instance)]));
    }

    matching(instances: Instances, application: Pick<Instance, 'url' | 'identifier'>) {
        const { sameBundle, otherBundles } = instances.ofApplication(application);
        const [attached, foreign] = Array.partition(otherBundles, (each) => (this.isAttached(each) ? Result.succeed(each) : Result.fail(each)));
        return { matched: Array.isReadonlyArrayNonEmpty(sameBundle) ? sameBundle : attached, foreign };
    }

    // --- [TRANSITIONS]

    with(change: Partial<Pick<TargetState, 'target' | 'lastBundle' | 'attached' | 'bundleByInstance' | 'leases' | 'opened'>>) {
        const next = new TargetState({ ...this, ...change });
        return change.bundleByInstance === undefined ? next : new TargetState({ ...next, departed: HashMap.removeMany(HashMap.union(this.departed, this.bundleByKnownInstance), HashMap.keys(next.bundleByInstance)) });
    }

    release(released: TargetState['leases']) {
        const leases = released.reduce((remaining, each) => Option.match(Array.findFirstIndex(remaining, Equal.equals(each)), { onNone: () => remaining, onSome: (index) => Array.remove(remaining, index) }), this.leases);
        return this.with({ leases });
    }

    attach(bundle: string, instances: Instances) {
        const next = this.with({ attached: HashSet.add(this.attached, bundle) });
        return next.with({ bundleByInstance: bundlesOf(instances.running.filter((row) => next.isAttached(row))) });
    }

    updateInstances({ appeared, disappeared }: { readonly appeared: readonly Instance[]; readonly disappeared: readonly Instance[] }) {
        const instances = disappeared.map(({ instance }) => instance);
        return this.with({ bundleByInstance: HashMap.union(HashMap.removeMany(this.bundleByInstance, instances), bundlesOf(appeared.filter((row) => this.isAttached(row)))) });
    }

    removeInstances(removed: Iterable<Id>) {
        const instances = HashSet.fromIterable(removed);
        const ended = Option.filter(this.target, ({ instance }) => HashSet.has(instances, instance));
        return this.with({
            target: Option.isSome(ended) ? Option.none() : this.target,
            lastBundle: Option.firstSomeOf([Option.map(ended, ({ bundle }) => bundle), this.lastBundle]),
            bundleByInstance: HashMap.removeMany(this.bundleByInstance, instances),
            leases: this.leases.filter(({ instance }) => !HashSet.has(instances, instance)),
            opened: HashSet.difference(this.opened, instances),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInstance = Schema.decodeOption(Id);
const bundlesOf = (rows: readonly Instance[]) => HashMap.fromIterable(rows.map(({ instance, url }) => [instance, url.href] as const));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TargetState };
