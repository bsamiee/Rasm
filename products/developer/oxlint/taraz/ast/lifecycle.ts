import type { ESTree } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';

// --- [VALUES] --------------------------------------------------------------------------

const DEFINITIONS = { Component: ['define'], Html: ['component'], OpenTui: ['component'] };
const BUILDERS = new Set(['logic', 'make']);
const ARRAY_METHODS = new Set(['every', 'filter', 'find', 'findIndex', 'findLast', 'findLastIndex', 'flatMap', 'forEach', 'map', 'reduce', 'reduceRight', 'some', 'sort', 'toSorted']);
const EFFECT_ARRAY = { Array: ['every', 'filter', 'filterMap', 'findFirst', 'findLast', 'flatMap', 'forEach', 'map', 'some'] };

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

    static of(program: Program, names: readonly string[]): readonly Lifecycle[] {
        const callable = (node: Site) => {
            const value = program.origin(node);
            const declaration = program.isFixed(value) ? program.definition(value)?.node : undefined;
            return Nodes.isCallable(value) ? value : Nodes.as(declaration, 'FunctionDeclaration');
        };
        return program
            .members(DEFINITIONS)
            .flatMap((member) => Nodes.call(member) ?? [])
            .flatMap((defined) => program.uses(defined))
            .flatMap((use) => {
                const builder = Nodes.owner(use, 'MemberExpression', 'object');
                const spec = BUILDERS.has(Nodes.key(builder) ?? '') ? Nodes.call(builder)?.arguments[0] : undefined;
                return names.flatMap((callback) => {
                    const property = program.property(spec, callback);
                    const table = callback === 'update' ? Nodes.as(program.origin(property, 'unescaped'), 'ObjectExpression') : undefined;
                    const handlers = [property, ...[...new Set(table?.properties.map(Nodes.key))].map((key) => (key === undefined ? undefined : program.property(table, key)))].flatMap((held) => callable(held) ?? []);
                    return handlers.map((value) => new Lifecycle(program, callback, value));
                });
            });
    }

    calls(callable: ESTree.Node): readonly ESTree.CallExpression[] {
        const program = this.#program;
        const parts = this.callback === 'parts' && Nodes.isCallable(this.value) ? Nodes.as(this.value.params[0], 'Identifier') : undefined;
        return program.uses(callable).flatMap((use) => {
            const call = Nodes.call(use) ?? Nodes.owner(use, 'CallExpression', 'arguments');
            const method = Nodes.as(call?.callee, 'MemberExpression');
            const runs =
                (call?.arguments[0] === use && program.isNative(method, ARRAY_METHODS)) ||
                (call?.arguments[1] === use && (program.is(call.callee, EFFECT_ARRAY) || program.isGlobal(Nodes.receiver(call, 'from'), 'Array'))) ||
                (call?.arguments.at(-1) === use && parts !== undefined && program.variable(Nodes.receiver(call, 'part'))?.identifiers.includes(parts) === true);
            return call !== undefined && (call.callee === use || runs) ? [call] : [];
        });
    }

    evaluates(node: ESTree.Node, calls: (owner: ESTree.Node) => readonly (ESTree.Node | undefined)[] = (owner) => this.calls(owner), seen: ReadonlySet<ESTree.Node> = new Set()): boolean {
        const owner = Nodes.closest(node, Nodes.isCallable);
        return owner === this.value || (owner !== undefined && !seen.has(owner) && calls(owner).some((call) => call !== undefined && this.evaluates(call, calls, new Set([...seen, owner]))));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DEFINITIONS, Lifecycle };
