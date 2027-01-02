# [DARBAST]

Darbast builds Rhino 9 and Grasshopper 2 plug-ins with the .NET SDK. Set the project SDK to `Darbast/<version>`, set `PlugInId` to the plug-in’s GUID and reference the managed SDK packages for the installed host. Rhino supplies those assemblies at runtime.

For a single assembly, export your own Rhino `PlugIn` or Grasshopper `Plugin` subclass. The default extension is `.rhp`. Set `PublishExtension` to `.gha` for Grasshopper.

For isolated dependencies, reference `Rasm.RhinoCommon` and set `PlugInDefinition` to the qualified name of a type implementing `IDefined<PlugInDefinition>`. For Grasshopper components, reference `Rasm.Grasshopper` and set `GrasshopperDefinition` to the component declaration. On its own this builds a `.gha`. With a Rhino definition it adds components to the `.rhp`.

Keep the published files together. The isolated shell opens its adjacent body DLL in a separate `AssemblyLoadContext` and resolves dependencies from the body’s `.deps.json`. Darbast writes the Yak manifest and generates a `.rui` file for declared toolbars.

`yak-files.json` lists each distribution’s files relative to the publish directory. Stage only the listed paths when building an archive. The `mac` and `win` lists respect both platform restrictions and runtime identifiers. A project without platform declarations uses `any` for a universal archive.

Supply `icons/mark.ico` for Rhino and `icons/mark.png` for Yak, or use `icons/mark.svg` with `usvg`, `svg_to_ico` and `resvg` on the build path. Command SVGs use `usvg` to generate the light and dark resources that Rhino selects by theme.
