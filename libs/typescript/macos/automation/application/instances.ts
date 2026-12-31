import { Array, Data, Function, Option, Record, Result, Struct } from 'effect';
import { Instance } from '#/application/instance';

// --- [TYPES] ---------------------------------------------------------------------------

class Instances extends Data.Class<{ readonly entries: readonly Instance[] }> {
    static readonly empty = new Instances({ entries: [] });

    get running() {
        return Instances.#running(this);
    }

    get(instance: Instance['instance']) {
        return Record.get(Instances.#byInstance(this), instance);
    }

    isRunning(instance: Instance['instance']) {
        return Option.exists(this.get(instance), Instance.isRunning);
    }

    ofApplication({ url, identifier }: Pick<Instance, 'url' | 'identifier'>) {
        const [sameBundle, otherBundles] = Array.partition(Instances.#byIdentifier(this).get(identifier) ?? [], (each) => (each.url.href === url.href ? Result.succeed(each) : Result.fail(each)));
        return { sameBundle, otherBundles };
    }

    static readonly #running = Function.memoize(({ entries }: Instances) => entries.filter(Instance.isRunning));
    static readonly #byInstance = Function.memoize(({ entries }: Instances) => Record.fromIterableBy(entries, Struct.get('instance')));
    static readonly #byIdentifier = Function.memoize((instances: Instances) => Map.groupBy(instances.running, Struct.get('identifier')));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Instances };
