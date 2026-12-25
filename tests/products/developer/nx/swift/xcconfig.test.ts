import { Xcconfig } from '@rasm/nx-swift/xcconfig';
import { NxRuntime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Function, Option, Record, Struct } from 'effect';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const PATHS = { FILENAME: 'Some File.txt', FRAMEWORK: '/tmp/Products/Anything.framework', ABSOLUTE: '//foo/./bar/', RELATIVE: 'foo/../bar/./baz/', WORD: 'This', VERSION: '1.2.3.4', DIGIT: '7ab' };

// --- [TESTS] ---------------------------------------------------------------------------

describe(Xcconfig.evaluate, () => {
    it.for<{ readonly rule: string; readonly statements: readonly string[]; readonly evaluated: Record.ReadonlyRecord<string, string | undefined> }>([
        { rule: 'a value naming its own setting continues with the one below it (inheritance of MacroEvaluationTests)', statements: ['X = a', 'X = ($(X))', 'X = {$(value)}', 'X = [$(X)]', 'X = <$(inherited)>'], evaluated: { X: '<[{(a)}]>' } },
        { rule: 'two settings naming each other each continue with their next lower value (interleavedInheritance)', statements: ['X = a', 'Y = b', 'X = ($(Y))', 'Y = {$(X)}', 'X = [$(Y)]', 'Y = <$(X)>,<$(Y)>'], evaluated: { X: '[<({a})>,<{(b)}>]', Y: '<[{(b)}]>,<{[b]}>' } },
        { rule: 'a nested name is read once its inner reference is', statements: ['SETTING_NO = plain', 'SETTING_YES = fast', 'ON = YES', 'A = $(SETTING_$(OFF:default=NO))', 'B = $(SETTING_${ON})'], evaluated: { A: 'plain', B: 'fast' } },
        { rule: 'a value keeps a dollar sign and a comment ends it', statements: ["FLAGS = -DX='$' // one", 'FLAGS = $(inherited) -DY;'], evaluated: { FLAGS: "-DX='$' -DY" } },
        { rule: 'a setting nothing states is no value, unless a default is', statements: ['A = $(MISSING)/one', 'B = $(MISSING:default=two)', 'C = $()/three'], evaluated: { A: undefined, B: 'two', C: '/three' } },
    ])('$rule', async ({ statements, evaluated }, { workspace }) => {
        const { assignments } = await NxRuntime(Xcconfig.read(workspace.write({ 'App.xcconfig': `${statements.join('\n')}\n` }).root, 'App.xcconfig'));

        const { setting } = Xcconfig.evaluate(assignments, { unstated: Function.constUndefined });

        expect(Record.map(evaluated, (_, name) => Option.getOrUndefined(setting(name)))).toStrictEqual(evaluated);
    });

    it('applies the operators of swift-build', () => {
        const { expand } = Xcconfig.evaluate(Xcconfig.assignments(PATHS), { unstated: Function.constUndefined });
        const applied = {
            '$(FILENAME:identifier)': 'Some_File_txt',
            '$(FILENAME:rfc1034identifier:lower)': 'some-file-txt',
            '$(DIGIT:rfc1034identifier)': '-ab',
            '$(FRAMEWORK:dir)': '/tmp/Products/',
            '$(WORD:dir)': './',
            '$(FRAMEWORK:file)': 'Anything.framework',
            '$(FRAMEWORK:base)': 'Anything',
            '$(FRAMEWORK:suffix)': '.framework',
            '$(ABSOLUTE:standardizepath)': '/foo/bar',
            '$(RELATIVE:standardizepath)': 'foo/../bar/baz',
            '$(WORD:upper)': 'THIS',
            '$(WORD:not)': 'YES',
            '$(VERSION:truncatedversion)': '1.2.3',
        };

        expect(Record.map(applied, (_, text) => Option.getOrUndefined(expand(text)))).toStrictEqual(applied);
    });

    it.for([
        { config: 'Debug', target: 'Clipper_Effects', evaluated: { LEVEL: 'none', MATH: 'fast', STRIP: 'last' } },
        { config: 'Release', target: 'Clipper', evaluated: { LEVEL: 'size', MATH: 'safe', STRIP: 'last' } },
    ])('takes the last value whose conditions hold for $config of $target, a later plain one included', ({ config, target, evaluated }) => {
        const settings = ['LEVEL', 'LEVEL[config=Deb*]', 'LEVEL[sdk=iphoneos*]', 'LEVEL[arch=*][config=Release]', 'MATH', 'MATH[target=*_Effects]', 'STRIP[config=*]', 'STRIP'];
        const values = ['speed', 'none', 'phone', 'size', 'safe', 'fast', 'first', 'last'];
        const assignments = settings.flatMap((key, index) => Xcconfig.assignments({ [key]: values[index] ?? '' }));

        const { setting } = Xcconfig.evaluate(assignments, { conditions: { config, target }, unstated: Function.constUndefined });

        expect(Record.map(evaluated, (_, name) => Option.getOrUndefined(setting(name)))).toStrictEqual(evaluated);
    });
});

describe(Xcconfig.read, () => {
    it('reads each include at its own line, a file that includes its reader once, and same-named files of two folders apart', async ({ workspace }) => {
        workspace.write({
            'App.xcconfig': 'A = before\n#include "shared/Base.xcconfig"\nB = after\n#include? "Absent.xcconfig"\n# include "Late.xcconfig"\n',
            'Base.xcconfig': 'ROOT = yes\n',
            'Late.xcconfig': 'B = late\n',
            'shared/Base.xcconfig': '#include "../App.xcconfig"\n#include "../Base.xcconfig"\nA = included\nB = included\n',
        });

        const { files, assignments } = await NxRuntime(Xcconfig.read(workspace.root, 'App.xcconfig'));

        expect(files.map(Struct.get('path'))).toStrictEqual(['App.xcconfig', 'shared/Base.xcconfig', 'Base.xcconfig', 'Late.xcconfig']);
        expect(assignments.map(({ name, value }) => `${name}=${value}`)).toStrictEqual(['A=before', 'ROOT=yes', 'A=included', 'B=included', 'B=after', 'B=late']);
    });

    it('joins the lines a backslash continues as swift-build does (Multiline.xcconfig of MacroParsingTests)', async ({ workspace }) => {
        workspace.write({
            'Lines.xcconfig': ['A = $(A) $(B) \\', '$(C)', String.raw`B = $(D) \ // comment 1`, '$(E) \\', "$(F); // note the trailing optional ';'", 'C = \\', '    $(G) \\', String.raw`    \ // comment 3`, '    $(H)', String.raw`D = \ // comment 4`, '    $(I);', 'E = // comment 5', String.raw`F = A \ B`].join('\r\n'),
        });

        const { assignments } = await NxRuntime(Xcconfig.read(workspace.root, 'Lines.xcconfig'));

        expect(assignments.map(({ name, value }) => [name, value])).toStrictEqual([
            ['A', '$(A) $(B) $(C)'],
            ['B', '$(D) $(E) $(F)'],
            ['C', '$(G) $(H)'],
            ['D', '$(I)'],
            ['E', ''],
            ['F', String.raw`A \ B`],
        ]);
    });
});
