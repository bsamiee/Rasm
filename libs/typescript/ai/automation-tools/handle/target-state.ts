import { Instance } from '@rasm/macos-automation/application/instance';
import { Array, Context, Effect, Equal, HashMap, HashSet, Option, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Id = Instance.fields.instance;
const Bundles = Schema.HashMap(Id, Schema.String);
const Hold = Schema.TaggedUnion({ using: { instance: Id }, launching: { instance: Id, name: Schema.String }, quitting: { instance: Id } });

class TargetState extends Schema.Class<TargetState, { readonly brand: unique symbol }>('@rasm/automation-tools/handle/target-state/TargetState')({
    held: Schema.OptionFromOptionalKey(Schema.Struct({ instance: Id, bundle: Schema.String })),
    named: Schema.OptionFromOptionalKey(Schema.String),
    attached: Schema.HashSet(Schema.String),
    seen: Bundles,
    departed: Bundles,
    holds: Schema.Array(Hold).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]), { encodingStrategy: 'omit' })),
    opened: Schema.HashSet(Id),
}) {
    static readonly Hold = Hold;
    static readonly Handle = Context.Reference<TargetState>('@rasm/automation-tools/target/Target', { defaultValue: () => new TargetState({ held: Option.none(), named: Option.none(), attached: HashSet.empty(), seen: HashMap.empty(), departed: HashMap.empty(), holds: [], opened: HashSet.empty() }) });

    // --- [READS]

    get known() {
        return Option.match(this.held, { onNone: () => this.seen, onSome: ({ instance, bundle }) => HashMap.set(this.seen, instance, bundle) });
    }

    get holding() {
        return HashSet.fromIterable([...Option.toArray(this.held), ...this.holds].map(({ instance }) => instance));
    }

    targets(instance: Instance['instance']) {
        return Option.exists(this.held, (held) => held.instance === instance);
    }

    attaches({ instance, url }: { readonly instance: Instance['instance']; readonly url?: URL | undefined }) {
        const bundle = Option.firstSomeOf([Option.fromUndefinedOr(url?.href), HashMap.get(this.seen, instance), HashMap.get(this.departed, instance)]);
        return HashSet.has(this.holding, instance) || Option.exists(bundle, (href) => HashSet.has(this.attached, href));
    }

    quitting(instance: Instance['instance']) {
        return this.holds.some(Equal.equals(Hold.cases.quitting.make({ instance })));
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

    release(taken: TargetState['holds']) {
        const holds = taken.reduce((left, each) => Option.match(Array.findFirstIndex(left, Equal.equals(each)), { onNone: () => left, onSome: (at) => Array.remove(left, at) }), this.holds);
        return this.with({ holds });
    }

    attach(bundle: string, rows: readonly Instance[]) {
        const next = this.with({ attached: HashSet.add(this.attached, bundle) });
        return next.with({ seen: bundlesOf(Record.values(Instance.running(rows)).filter((row) => next.attaches(row))) });
    }

    listed({ appeared, disappeared }: { readonly appeared: readonly Instance[]; readonly disappeared: Iterable<Instance['instance']> }) {
        return this.with({ seen: HashMap.union(HashMap.removeMany(this.seen, disappeared), bundlesOf(appeared.filter((row) => this.attaches(row)))) });
    }

    without(gone: Iterable<Instance['instance']>) {
        const left = HashSet.fromIterable(gone);
        const [ended, held] = Option.match(this.held, { onNone: () => [Option.none(), this.held] as const, onSome: ({ instance, bundle }) => (HashSet.has(left, instance) ? ([Option.some(bundle), Option.none()] as const) : ([Option.none(), this.held] as const)) });
        return this.with({ held, named: Option.orElse(ended, () => this.named), seen: HashMap.removeMany(this.seen, left), holds: this.holds.filter(({ instance }) => !HashSet.has(left, instance)), opened: HashSet.difference(this.opened, left) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInstance = Schema.decodeOption(Id);
const bundlesOf = (rows: readonly Instance[]) => HashMap.fromIterable(rows.map(({ instance, url }) => [instance, url.href] as const));

// --- [EXPORTS] -------------------------------------------------------------------------

export { TargetState };
