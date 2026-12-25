import { Array, Data, Function, Record, Result, Struct } from 'effect';
import { Instance } from '#/application/instance';

// --- [TYPES] ---------------------------------------------------------------------------

class Instances extends Data.Class<{ readonly entries: readonly Instance[] }> {
    static readonly #byInstance = Function.memoize(({ entries }: Instances) => Record.fromIterableBy(entries, Struct.get('instance')));
    static readonly #running = Function.memoize(({ entries }: Instances) => entries.filter(Instance.isRunning));
    static readonly #byIdentifier = Function.memoize((instances: Instances) => Map.groupBy(instances.running, Struct.get('identifier')));

    get running() {
        return Instances.#running(this);
    }

    get(instance: Instance['instance']) {
        return Record.get(Instances.#byInstance(this), instance);
    }

    isRunning(instance: Instance['instance']) {
        const found = Instances.#byInstance(this)[instance];
        return found !== undefined && Instance.isRunning(found);
    }

    ofApplication({ url, identifier }: Pick<Instance, 'url' | 'identifier'>) {
        const [sameBundle, otherBundles] = Array.partition(Instances.#byIdentifier(this).get(identifier) ?? [], (each) => (each.url.href === url.href ? Result.succeed(each) : Result.fail(each)));
        return { sameBundle, otherBundles };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Instances };
