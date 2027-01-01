# [DARBAST]

Darbast is an MSBuild SDK for Rhino 9 and Grasshopper 2 plug-ins. It builds a host assembly and loads the plug-in body and its dependencies in a separate `AssemblyLoadContext`.

Set the project SDK to `Darbast/<version>` and give `PlugInId` the plug-in’s GUID. For a Rhino plug-in, implement `IDefined<PlugInDefinition>` on `<ProjectName>PlugIn` in the root namespace. Set `PlugInDefinition` to the fully qualified type name if you use another name.

Set `GrasshopperDefinition` to add components to a Rhino plug-in. For a standalone Grasshopper plug-in, set `TargetExt` to `.gha` and use `PlugInDefinition` for the component declaration.

Keep the published files together. The host assembly loads the adjacent body DLL and resolves dependencies from its `.deps.json` file. Darbast also writes the Yak manifest and generates a `.rui` file for declared toolbars.
