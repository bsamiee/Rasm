import { Instance } from '@rasm/macos-automation/application/instance';
import type { Instances } from '@rasm/macos-automation/application/instances';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { Array, Context, Effect, Equal, Function, HashMap, HashSet, Option, Result, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Id = Instance['instance'];

const Id = Instance.fields.instance;
const Bundles = Schema.HashMap(Id, Schema.String);
const Selection = Schema.Struct({ instance: Id, bundle: Schema.String });
const Opening = Schema.Struct({ revision: Schema.Natural, candidate: Schema.optionalKey(Selection) });
const InstanceLease = Schema.TaggedUnion({ using: { instance: Id }, ...Struct.Record(['launching', 'quitting'], { instance: Id, name: Schema.String }) });
const Issued = Schema.Struct({ watch: Schema.OptionFromOptionalKey(Schema.String.check(Schema.isUUID())), origin: Schema.OptionFromOptionalKey(Schema.TaggedUnion(Struct.Record(['element', 'clipboard'], { locator: InterfaceElement.Locator }))) });

class TargetState extends Schema.Class<TargetState, { readonly brand: unique symbol }>('@rasm/automation-tools/target-state/TargetState')({
    target: Schema.OptionFromOptionalKey(Selection),
    opening: Opening.pipe(Schema.withDecodingDefaultKey(Effect.succeed({ revision: 0 }), { encodingStrategy: 'omit' })),
    lastBundle: Schema.OptionFromOptionalKey(Schema.String),
    attached: Schema.HashSet(Schema.String),
    bundleByInstance: Bundles,
    departed: Bundles,
    leases: Schema.Array(InstanceLease).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]), { encodingStrategy: 'omit' })),
    opened: Schema.HashSet(Id),
    issued: Schema.HashMap(Id, Schema.HashMap(InterfaceElement.Ref, Issued)),
}) {
    static readonly decodeInstance = Schema.decodeUnknownOption(Id);
    static readonly Current = Context.Reference<TargetState>('@rasm/automation-tools/target-state/Current', {
        defaultValue: () => new TargetState({ target: Option.none(), opening: { revision: 0 }, lastBundle: Option.none(), attached: HashSet.empty(), bundleByInstance: HashMap.empty(), departed: HashMap.empty(), leases: [], opened: HashSet.empty(), issued: HashMap.empty() }),
    });

    // --- [READS]

    get selected() {
        return Option.orElse(Option.fromUndefinedOr(this.opening.candidate), () => this.target);
    }

    get bundleByKnownInstance() {
        return Option.match(this.selected, { onNone: () => this.bundleByInstance, onSome: ({ instance, bundle }) => HashMap.set(this.bundleByInstance, instance, bundle) });
    }

    static readonly #leased = Function.memoize(({ target, opening, leases }: TargetState) => HashSet.fromIterable([...Option.toArray(target), ...Array.fromNullishOr(opening.candidate), ...leases].map(Struct.get('instance'))));

    get leased() {
        return TargetState.#leased(this);
    }

    isTarget(instance: Id, revision = this.opening.revision) {
        return revision === this.opening.revision && Option.exists(this.selected, (target) => target.instance === instance);
    }

    issuedTo(instance: Id, ref: number) {
        return Option.flatMap(HashMap.get(this.issued, instance), HashMap.get(ref));
    }

    isAttached({ instance, url }: { readonly instance: Id; readonly url?: URL | undefined }) {
        const bundle = url?.href ?? Option.getOrUndefined(HashMap.get(this.bundleByInstance, instance)) ?? Option.getOrUndefined(HashMap.get(this.departed, instance));
        return HashSet.has(this.leased, instance) || (bundle !== undefined && HashSet.has(this.attached, bundle));
    }

    hasLease(tag: TargetState['leases'][number]['_tag'], instance: Id) {
        return this.leases.some((lease) => lease._tag === tag && lease.instance === instance);
    }

    bundleOf(query: string) {
        return Option.flatMap(TargetState.decodeInstance(query), (instance) => Option.firstSomeOf([HashMap.get(this.bundleByKnownInstance, instance), HashMap.get(this.departed, instance)]));
    }

    matching(instances: Instances, application: Pick<Instance, 'url' | 'identifier'>) {
        const { sameBundle, otherBundles } = instances.ofApplication(application);
        const [attached, foreign] = Array.partition(otherBundles, (each) => (this.isAttached(each) ? Result.succeed(each) : Result.fail(each)));
        return { matched: Array.isReadonlyArrayNonEmpty(sameBundle) ? sameBundle : attached, foreign };
    }

    // --- [TRANSITIONS]

    with(change: Partial<Pick<TargetState, 'target' | 'opening' | 'lastBundle' | 'attached' | 'bundleByInstance' | 'leases' | 'opened' | 'issued'>>) {
        const departed = change.bundleByInstance === undefined ? this.departed : HashMap.removeMany(HashMap.union(this.departed, this.bundleByKnownInstance), HashMap.keys(change.bundleByInstance));
        return new TargetState({ ...this, ...change, departed });
    }

    issue(instance: Id, refs: Iterable<number>, { watch, originOf, replace = false }: { readonly watch: Option.Option<string>; readonly originOf: (ref: number) => (typeof Issued.Type)['origin']; readonly replace?: boolean | undefined }) {
        const entries = Array.reduce(refs, Option.getOrElse(HashMap.get(this.issued, instance), HashMap.empty<number, typeof Issued.Type>), (issued, ref) =>
            HashMap.modifyAt(issued, ref, (prior) => {
                const isKept = Option.exists(prior, (each) => (Equal.equals(each.watch, watch) ? Option.isSome(each.origin) : !replace));
                return isKept ? prior : Option.some({ watch, origin: originOf(ref) });
            }),
        );
        return this.with({ issued: HashMap.set(this.issued, instance, entries) });
    }

    select({ instance, bundle }: typeof Selection.Type) {
        return this.with({ target: Option.some({ instance, bundle }), opening: { revision: this.opening.revision }, lastBundle: Option.some(bundle), attached: HashSet.add(this.attached, bundle), bundleByInstance: HashMap.set(this.bundleByInstance, instance, bundle), opened: HashSet.add(this.opened, instance) });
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
        return this.with({ issued: HashMap.removeMany(this.issued, instances), bundleByInstance: HashMap.union(HashMap.removeMany(this.bundleByInstance, instances), bundlesOf(appeared.filter((row) => this.isAttached(row)))) });
    }

    removeInstances(removed: Iterable<Id>) {
        const instances = HashSet.fromIterable(removed);
        const ended = Option.filter(this.target, ({ instance }) => HashSet.has(instances, instance));
        const { candidate } = this.opening;
        return this.with({
            target: Option.isSome(ended) ? Option.none() : this.target,
            opening: candidate !== undefined && HashSet.has(instances, candidate.instance) ? { revision: this.opening.revision } : this.opening,
            lastBundle: Option.firstSomeOf([Option.map(ended, ({ bundle }) => bundle), this.lastBundle]),
            bundleByInstance: HashMap.removeMany(this.bundleByInstance, instances),
            leases: this.leases.filter(({ instance }) => !HashSet.has(instances, instance)),
            opened: HashSet.difference(this.opened, instances),
            issued: HashMap.removeMany(this.issued, instances),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundlesOf = (rows: readonly Instance[]) => HashMap.fromIterable(rows.map(({ instance, url }) => [instance, url.href] as const));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TargetState };
