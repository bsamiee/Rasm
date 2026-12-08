import { Color } from '@rasm/color/color';
import type { Grid } from '@rasm/iconography/source/grid';
import { spaces } from 'colorjs.io/fn';
import { Array, Result, Schema, SchemaTransformation, SemVer, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const hosts = {
    ID: { product: 'IDSN', pluginsInfo: true, opacity: 0.65 },
    PS: { product: 'PHSP', pluginsInfo: true, opacity: 0.8 },
    aftereffects: { product: 'AEFT', pluginsInfo: true, opacity: 0.65 },
    premierepro: { product: 'PPRO', pluginsInfo: true, opacity: 0.65 },
    ame: { product: 'AME', pluginsInfo: true, opacity: 0.65 },
    AI: { product: 'ILST', pluginsInfo: false, opacity: 0.65 },
} as const;
const themes = { lightest: 'light', light: 'light', medium: 'dark', dark: 'dark', darkest: 'dark' } as const;
const iconSizes = { toolbar: 23, pluginList: 24 } as const;
const spectrum = { canvas: { width: 20, height: 20 }, padding: 1, stroke: { width: 1.5, cap: 'round', join: { _tag: 'Round' } }, subdivision: 1 / 4, paint: { _tag: 'Outline' } } as const satisfies typeof Grid.Encoded;
const grid = {
    pluginList: spectrum,
    toolbar: { ...spectrum, canvas: Struct.Record(['width', 'height'], iconSizes.toolbar), padding: spectrum.padding + (iconSizes.toolbar - spectrum.canvas.width) / 2 },
} as const satisfies Record<keyof typeof iconSizes, typeof Grid.Encoded>;

// --- [MODELS] --------------------------------------------------------------------------

const Version = Schema.SemVerFromString.check(Schema.makeFilter((version) => !(SemVer.isPrerelease(version) || SemVer.hasBuild(version)), { expected: 'major.minor.patch' }));
const Flag = Schema.optionalKey(Schema.Boolean);
const Size = Schema.optionalKey(Schema.Struct({ width: Schema.Finite, height: Schema.Finite }));
const Side = Schema.Int.check(Schema.isGreaterThan(0));
const Domains = Schema.Union([Schema.NonEmptyArray(Schema.String), Schema.Literal('all')]);
const LocalizedString = Schema.Union([Schema.NonEmptyString, Schema.StructWithRest(Schema.Struct({ default: Schema.NonEmptyString }), [Schema.Record(Schema.String, Schema.NonEmptyString)])]);
const Theme = Schema.Literals(Struct.keys(themes));
const Host = Schema.Struct({ app: Schema.Literals(Struct.keys(hosts)), minVersion: Version });
const Hosts = Schema.NonEmptyArray(Host);
const Icon = Schema.Struct({
    width: Side,
    height: Side,
    path: Schema.String,
    scale: Schema.Finite.pipe(Schema.Array, Schema.optionalKey),
    theme: Schema.Literals([...Theme.literals, 'all']).pipe(Schema.Array, Schema.optionalKey),
    species: Schema.Literals(['generic', ...Struct.keys(iconSizes)]).pipe(Schema.Array, Schema.optionalKey),
}).check(
    Schema.makeFilter(({ width, height }) => width === height || `width ${width} differs from height ${height}`),
    Schema.makeFilter(({ width, species = [] }) => {
        const mismatches = Array.filterMap(species, (kind) => (kind === 'generic' || iconSizes[kind] === width ? Result.failVoid : Result.succeed(`${kind} takes ${iconSizes[kind]}`)));
        return Array.isReadonlyArrayEmpty(mismatches) || `species ${mismatches.join(', ')} at 1x, received ${width}`;
    }),
);
const Icons = Icon.pipe(Schema.Array, Schema.optionalKey);
const Entrypoint = Schema.Struct({
    id: Schema.NonEmptyString,
    label: LocalizedString,
    description: Schema.optionalKey(LocalizedString),
    hostUIContext: Schema.optionalKey(Schema.Struct(Struct.Record(['hideFromMenu', 'hideFromPluginsPanel', 'shouldReanimateAsFloatingPanel', 'allowViewPersistence'], Flag))),
});

class UxpManifest extends Schema.Class<UxpManifest, { readonly brand: unique symbol }>('UxpManifest')(
    Schema.Struct({
        manifestVersion: Schema.Literals([5, 6]),
        id: Schema.NonEmptyString,
        name: Schema.NonEmptyString,
        version: Version,
        main: Schema.optionalKey(Schema.String),
        host: Host.pipe(
            Schema.fieldsAssign({
                maxVersion: Schema.optionalKey(Version),
                data: Schema.optionalKey(Schema.Struct({ apiVersion: Schema.optionalKey(Schema.Literals([1, 2])), loadEvent: Schema.optionalKey(Schema.Literals(['use', 'startup'])), enableMenuRecording: Flag })),
            }),
        ),
        icons: Icons,
        strings: Schema.optionalKey(Schema.Union([Schema.String, Schema.Record(Schema.String, LocalizedString)])),
        addon: Schema.optionalKey(Schema.Struct({ name: Schema.NonEmptyString })),
        entrypoints: Schema.Array(
            Schema.Union([
                Entrypoint.pipe(Schema.fieldsAssign({ type: Schema.Literal('command'), shortcut: Schema.optionalKey(Schema.Struct({ mac: Schema.optionalKey(Schema.String), win: Schema.optionalKey(Schema.String) })) })),
                Entrypoint.pipe(Schema.fieldsAssign({ type: Schema.Literal('panel'), minimumSize: Size, maximumSize: Size, preferredDockedSize: Size, preferredFloatingSize: Size, allowViewPersistence: Flag, icons: Icons })),
            ]).pipe(Schema.toTaggedUnion('type')),
        ),
        requiredPermissions: Schema.Struct({
            localFileSystem: Schema.optionalKey(Schema.Literals(['plugin', 'request', 'fullAccess'])),
            network: Schema.optionalKey(Schema.Struct({ domains: Domains })),
            clipboard: Schema.optionalKey(Schema.Literals(['read', 'readAndWrite'])),
            launchProcess: Schema.optionalKey(Schema.Struct(Struct.Record(['schemes', 'extensions'], Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey)))),
            ipc: Schema.optionalKey(Schema.Struct({ enablePluginCommunication: Schema.Boolean, enableHostCommunication: Flag })),
            webview: Schema.optionalKey(
                Schema.Struct({
                    allow: Schema.Literal('yes'),
                    domains: Domains,
                    enableMessageBridge: Schema.optionalKey(Schema.Literals(['localAndRemote', 'localOnly', 'no'])),
                    allowLocalRendering: Schema.optionalKey(Schema.Literal('yes')),
                    allowAutomation: Flag,
                }),
            ),
            fonts: Schema.optionalKey(Schema.Literal('readInstalled')),
            ...Struct.Record(['allowCodeGenerationFromStrings', 'enableUserInfo', 'enableAddon'], Flag),
        }),
        featureFlags: Schema.optionalKey(Schema.Struct(Struct.Record(['unhandledRejection', 'uncaughtException', 'enableFillAsCustomAttribute', 'enableSWCSupport', 'enableAlerts', 'allowFocusOnClickForPanels', 'enableResizeObserver', 'enableUpdatedResizeBehavior'], Flag))),
    }).check(Schema.makeFilter(({ addon, manifestVersion, requiredPermissions: { enableAddon } }) => addon === undefined || (manifestVersion === 6 && enableAddon === true) || `addon requires manifestVersion 6 and requiredPermissions.enableAddon, received ${manifestVersion} and ${enableAddon ?? 'unset'}`)),
) {
    // --- [CONSTANTS]

    static readonly hosts = hosts;
    static readonly themes = themes;
    static readonly iconSizes = iconSizes;
    static readonly grid = grid;
    static readonly file = 'manifest.json';
    static readonly engine = { chrome: '118' } as const;

    // --- [SCHEMAS]

    static readonly Theme = Theme;
    static readonly Json = Schema.fromJsonString(UxpManifest);
    static readonly Identity = Schema.fromJsonString(Schema.Struct({ id: UxpManifest.fields.id, host: UxpManifest.fields.host.mapFields(Struct.pick(['app'])), requiredPermissions: UxpManifest.fields.requiredPermissions.mapFields(Struct.pick(['network'])) }));
    static readonly Package = Schema.fromJsonString(
        Schema.Struct({
            ...Struct.pick(UxpManifest.fields, ['id', 'name', 'version']),
            manifestVersion: Schema.Literals([4, ...UxpManifest.fields.manifestVersion.literals]),
            host: Schema.Union([Hosts, Host.pipe(Schema.decodeTo(Schema.toType(Hosts), SchemaTransformation.transform({ decode: Array.of, encode: Array.headNonEmpty })))]),
        }),
    );

    // --- [OPERATIONS]

    static readonly fill = (app: UxpManifest['host']['app'], theme: typeof Theme.Type): Color => {
        const channel = themes[theme] === 'light' ? 0 : 1;
        return Color.of(spaces.sRGB, [channel, channel, channel], hosts[app].opacity);
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { UxpManifest };
