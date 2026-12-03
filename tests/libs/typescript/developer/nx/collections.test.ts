import { dirname, join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { readJsonFile, workspaceRoot } from '@nx/devkit';
import { getExecutorInformation, getGeneratorInformation, type PackageJson } from '@nx/devkit/internal';
import { Option, Order, Predicate, Record, Schema, SchemaAST, Struct } from 'effect';
import type { ExecutorsJson, GeneratorsJson } from 'nx/src/config/misc-interfaces';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = fileURLToPath(import.meta.resolve('@rasm/nx/package.json'));
const { name, executors: executorsFile = '', generators: generatorsFile = '' } = readJsonFile<PackageJson>(MANIFEST);
const PROJECTS = { [name]: { name, root: relative(workspaceRoot, dirname(MANIFEST)) } };
const { executors = {}, generators = {} } = { ...readJsonFile<ExecutorsJson>(join(dirname(MANIFEST), executorsFile)), ...readJsonFile<GeneratorsJson>(join(dirname(MANIFEST), generatorsFile)) };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('executor collection', () => {
    it.for(Record.keys(executors))('resolves %s through Nx to an implementation that loads and a schema of the options its module declares and the words after --', (executor) => {
        const { implementationFactory, schema } = getExecutorInformation(name, executor, workspaceRoot, PROJECTS);
        const options = Option.liftPredicate(implementationFactory(), Predicate.hasProperty('options')).pipe(
            Option.flatMap(({ options: held }) => Option.liftPredicate(held, Schema.isSchema)),
            Option.flatMap(({ ast }) => Option.liftPredicate(ast, SchemaAST.isObjects)),
            Option.map(({ propertySignatures }) => ['__unparsed__', ...propertySignatures.map(Struct.get('name')).map(String)].toSorted(Order.String)),
        );

        expect({ loads: Predicate.isFunction(implementationFactory()), properties: Option.some(Record.keys(schema.properties).toSorted(Order.String)) }).toStrictEqual({ loads: true, properties: options });
    });

    it.for(Record.keys(generators))('resolves generator %s through Nx to a factory that loads', (generator) => {
        const { implementationFactory } = getGeneratorInformation(name, generator, workspaceRoot, PROJECTS);

        expect(Predicate.isFunction(implementationFactory())).toBe(true);
    });
});
