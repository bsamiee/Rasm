// --- [EXPORTS] -------------------------------------------------------------------------

export default { 'conformance/page-validation/dist': { source: { package: 'page-validation', inputs: ['rustWasm', '{workspaceRoot}/.config/patches/git/page-validation.patch'], system: 'x86_64-linux' }, commands: [['tsc', '--project', 'conformance/page-validation', '--declarationMap', 'false']] } };
