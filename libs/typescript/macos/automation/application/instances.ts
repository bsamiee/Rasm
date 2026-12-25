import { Array, Data, Function, Record, Result, Struct } from 'effect';
import { Instance } from '#/application/instance';

// --- [TYPES] ---------------------------------------------------------------------------

class Instances extends Data.Class<{ readonly rows: readonly Instance[] }> {
    static readonly #byInstance = Function.memoize(({ rows }: Instances) => Record.fromIterableBy(rows, Struct.get('instance')));
    static readonly #running = Function.memoize(({ rows }: Instances) => rows.filter(Instance.isAlive));
    static readonly #byIdentifier = Function.memoize((instances: Instances) => Map.groupBy(instances.running, Struct.get('identifier')));

    get running() {
        return Instances.#running(this);
    }

    get(instance: Instance['instance']) {
        return Record.get(Instances.#byInstance(this), instance);
    }

    isRunning(instance: Instance['instance']) {
        const found = Instances.#byInstance(this)[instance];
        return found !== undefined && Instance.isAlive(found);
    }

    of({ url, identifier }: Pick<Instance, 'url' | 'identifier'>) {
        const [here, elsewhere] = Array.partition(Instances.#byIdentifier(this).get(identifier) ?? [], (each) => (each.url.href === url.href ? Result.succeed(each) : Result.fail(each)));
        return { here, elsewhere };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Instances };
