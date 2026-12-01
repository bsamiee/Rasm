import { type } from 'node:os';
import { basename, delimiter, isAbsolute, posix } from 'node:path';
import process from 'node:process';
import { normalizePath } from '@nx/devkit';
import { Match, Option, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PRESETS = 'CMakePresets.json';
const VENDOR = 'rasm.dev/nx-cmake';
const MACRO = /\$(?<space>env|penv)?\{(?<name>\w+)\}/gu;
const HOST = { hostSystemName: process.platform === 'win32' ? 'Windows' : type(), pathListSep: delimiter };

// --- [MODELS] --------------------------------------------------------------------------

const Vendor = Schema.Struct({ [VENDOR]: Schema.optionalKey(Schema.Struct({ inputs: Schema.Record(Schema.String, Schema.Array(Schema.String)) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const expand = (named: Readonly<Record<string, string>>, environment: Readonly<Record<string, string>>) => (text: string) =>
    text.replaceAll(MACRO, (macro, space: string | undefined, name: string): string =>
        Match.value(space).pipe(
            Match.when(Match.undefined, () => named[name] ?? macro),
            Match.when('env', () => Option.match(Record.get(environment, name), { onNone: () => macro, onSome: expand(named, Record.remove(environment, name)) })),
            Match.orElse(() => `$env{${name}}`),
        ),
    );

const isRooted = (at: string) => isAbsolute(at) || at.search(MACRO) === 0;

const defineMacros =
    (source: string) =>
    (at: string, system: typeof HOST = HOST) => ({ sourceDir: at, sourceParentDir: `${at}/..`, sourceDirName: basename(source), fileDir: at, dollar: '$', ...system });

const locateWith = (root: string) => (macros: (at: string) => (text: string) => string) => (stated: string) => {
    const at = macros('.')(stated);
    return isRooted(at) ? at : posix.join(root, normalizePath(at));
};

const locateVendorInputs = (vendor: typeof Vendor.Type | undefined, root: string, source: string) => Record.map(vendor?.[VENDOR]?.inputs ?? {}, (stated) => stated.map(locateWith(root)((at) => expand(defineMacros(source)(at), {}))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { defineMacros, expand, HOST, isRooted, locateVendorInputs, locateWith, MACRO, PRESETS, Vendor };
