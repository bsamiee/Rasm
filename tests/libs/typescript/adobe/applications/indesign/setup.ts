import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock<unknown>(import('adobe:indesign'), () => {
    class Enumerator {
        readonly owner: string;
        readonly name: string;

        constructor(owner: string, name: string) {
            this.owner = owner;
            this.name = name;
        }

        equals(other: unknown): boolean {
            return other instanceof Enumerator && other.owner === this.owner && other.name === this.name;
        }

        toString() {
            return this.name;
        }
    }

    return { default: new Proxy({ Enumerator }, { get: (target, owner): unknown => Reflect.get(target, owner) ?? (typeof owner === 'string' && /^\p{Lu}/v.test(owner) ? new Proxy({}, { get: (_members, name) => (typeof name === 'string' ? new Enumerator(owner, name) : undefined) }) : undefined) }) };
});

vi.mock<unknown>(import('adobe:fs'), () => ({ default: {} }));
vi.mock<unknown>(import('adobe:uxp'), () => ({ default: {} }));
