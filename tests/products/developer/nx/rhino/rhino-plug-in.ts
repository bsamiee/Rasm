import { Record } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const rhinoPlugIn = (properties: Readonly<Record<string, string>> = {}, items = '') =>
    `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n${Record.collect({ TargetFramework: 'net10.0', TargetExt: '.rhp', IsPublishable: 'true', ...properties }, (name, value) => `    <${name}>${value}</${name}>\n`).join('')}  </PropertyGroup>\n${items}</Project>\n`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { rhinoPlugIn };
