// --- [EXPORTS] -------------------------------------------------------------------------

export default { engine: { source: { package: 'harfbuzz', inputs: ['flake', '{workspaceRoot}/.config/patches/git/harfbuzzjs-native.patch', '{projectRoot}/symbols.ts'], system: 'x86_64-linux' }, commands: [['tsdown', '--unbundle', '--out-dir', 'engine', 'src/index.ts', 'src/helpers.ts']] } };
