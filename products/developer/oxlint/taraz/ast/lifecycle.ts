import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';

// --- [VALUES] --------------------------------------------------------------------------

const DEFINITIONS = { Component: ['define'], Html: ['component'], OpenTui: ['component'] } satisfies Selector;
const BUILDERS = new Set(['logic', 'make']);
const ARRAY_METHODS = ['every', 'filter', 'find', 'findIndex', 'findLast', 'findLastIndex', 'flatMap', 'forEach', 'map', 'reduce', 'reduceRight', 'some', 'sort', 'toSorted'];
const EFFECT_ARRAY = { Array: ['every', 'filter', 'filterMap', 'findFirst', 'findLast', 'flatMap', 'forEach', 'map', 'some'] } satisfies Selector;

// --- [TYPES] ---------------------------------------------------------------------------

class Lifecycle {
    readonly callback: string;
    readonly value: ESTree.Node;
    readonly #program: Program;

    constructor(program: Program, callback: string, value: ESTree.Node) {
        this.#program = program;
        this.callback = callback;
        this.value = value;
    }

    static definitions(program: Program): readonly ESTree.CallExpression[] {
        return program.members(DEFINITIONS).flatMap((member) => Node.call(member) ?? []);
    }

    static of(program: Program, names: readonly string[]): readonly Lifecycle[] {
        return Lifecycle.definitions(program)
            .flatMap((defined) => program.uses(defined))
            .flatMap((use) => {
                const { name, call } = Node.access(use);
                const spec = BUILDERS.has(name) ? call?.arguments[0] : undefined;
                return names.flatMap((callback) => {
                    const property = program.property(spec, callback);
                    const table = callback === 'update' ? program.literal(property, 'ObjectExpression') : undefined;
                    const handlers = [property, ...new Set(table?.properties.map(Node.key)).values().map((key) => (key === undefined ? undefined : program.property(table, key)))];
                    return handlers.flatMap((handler) => program.callable(handler) ?? []).map((value) => new Lifecycle(program, callback, value));
                });
            });
    }

    calls(callable: ESTree.Node): readonly ESTree.CallExpression[] {
        const program = this.#program;
        const parts = this.callback === 'parts' && Node.isCallable(this.value) ? Node.as(this.value.params[0], 'Identifier') : undefined;
        return program.uses(callable).flatMap((use) => {
            const call = Node.call(use) ?? Node.owner(use, 'CallExpression', 'arguments');
            const method = Node.as(call?.callee, 'MemberExpression');
            const runs =
                (call?.arguments[0] === use && program.isNative(method, ARRAY_METHODS)) ||
                (call?.arguments[1] === use && (program.is(call.callee, EFFECT_ARRAY) || program.isGlobal(Node.receiver(call, 'from'), 'Array'))) ||
                (call?.arguments.at(-1) === use && parts !== undefined && program.variable(Node.receiver(call, 'part'))?.identifiers.includes(parts) === true);
            return call !== undefined && (call.callee === use || runs) ? [call] : [];
        });
    }

    evaluates(node: ESTree.Node, calls: (owner: ESTree.Node) => readonly (ESTree.Node | undefined)[] = (owner) => this.calls(owner), visited: ReadonlySet<ESTree.Node> = new Set()): boolean {
        const owner = Node.closest(node, Node.isCallable);
        return owner === this.value || (owner !== undefined && !visited.has(owner) && calls(owner).some((call) => call !== undefined && this.evaluates(call, calls, new Set([...visited, owner]))));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Lifecycle };
