---
name: host
description: "Use when driving a Rhino document, .3dm file, Grasshopper 2 canvas or Rhino.Compute request, or writing C++ against the Rhino SDK"
---

# [RHINO_HOST]

Use `rhino-mcp-platform` for Rhino documents and Grasshopper 2 canvases. Use Rhino.Compute for HTTP geometry calls. Leave applications in the background.

[REFERENCES]:
- [01]-[CPP_SDK](references/cpp-sdk.md): Build settings, types, ownership, threads, and interop of the C++ SDK
- [02]-[NATIVE_SURFACE](references/native-surface.md): Native or managed route to a Rhino capability

[SCRIPTS]:
- [01]-[INSTANCES](scripts/Instances.cs): Documents, slots, and Grasshopper 2 documents of each Rhino the router reaches

## [01]-[TOOLS]

Tools load through ToolSearch as `mcp__plugin_rhino_rhino-mcp-platform__<tool>`:
- `run_csharp` compiles C# 10 on Rhino's main thread, and `#r "<assembly>"` goes below line 1, where its server inserts `using` lines
- `g2_apply_graph` opens the Grasshopper 2 editor where none is open, then places, connects, and solves a whole definition in one call

Members come from installed assemblies, with `/Applications/Rhino 9.app/Contents/Frameworks/RhCore.framework/Versions/A/Resources` as `<rhcore>`:
- Referenced build of a project -> `inspect_external_assembly` of `roslyn-codelens`, `mode` `namespace` with one `namespaceFilter`
- Installed RhinoCommon -> `ilspycmd -t <Namespace.Type> <rhcore>/RhinoCommon.dll`
- Installed Grasshopper 2 -> `ilspycmd -t <Namespace.Type> <rhcore>/ManagedPlugIns/Grasshopper2Plugin.rhp/Grasshopper2.dll`

## [02]-[SESSION]

Sessions run in order:
1. `dotnet run scripts/Instances.cs` lists each Rhino with its slots, documents, and Grasshopper 2 documents
2. With none listed, `open -g -a "Rhino 9" --args -nosplash` opens an untitled document in the background, which the router adopts as a slot
3. `close_doc` saves the task's document to `path` or discards it, and Rhino then quits with no prompt

Rhino and its router follow host rules:
- Documents hold the listener a slot names, and a Rhino opened from Dock or Finder waits at its Start window with no document
- Launch arguments reach a new instance alone, so a Rhino at its Start window leaves it through File > New or a quit and the launch above
- Tool calls with no slot listed start a Rhino that takes focus, and one already at its Start window fails that start with `startup_timeout`
- Listeners start where RhinoAI's MCP auto-load option is on and one of its agents is enabled, or where `RHINO_MCP_AUTOSTART_PORT` holds a value
- Start, progress, Settings, and About panels hide while Rhino is inactive, and a window capture still shows them
- Quits with an edited document ask in a file panel, where Delete discards

Slots can change owners, and writes check their document:
- Resolve the `RhinoDoc` by full path and a known object ID inside the `run_csharp` call that writes it
- Write an issue copy with `Write3dmFile` and `UpdateDocumentPath = false`
- Reopen the written file with `File3dm.Read` and compare the changed object's ID, geometry, and units
- `save_doc` success and a matching object count can describe another revision
- Match `rhinocode list --json` to the process role and document path, and pass the full `pipeId` to `--rhino`
- `compute.geometry` entries belong to the worker
- GH2 edits target the active canvas. Record its document and existing wires before replacing connections

## [03]-[GRASSHOPPER_2]

- Use `g2_get_canvas_graph` to identify the current graph, document objects and wires before changing the active canvas
- Read port order and accepted types from `g2_describe_component`, and diagnostics from `g2_solve_canvas` after edits
- Apply connected components together with `g2_apply_graph`
- Save `.ghz` with `DocumentIO.Save` and read it with `DocumentIO.Open`
- For a batch, load the archive in a Rhino process with Grasshopper 2, duplicate it into an inert document, and expose the inner graph as a cluster
- Bind `Listen` and `Shout` by unique, case-sensitive user name
- Preserve tree paths, nulls, units, and tolerances across the boundary, and tell a missing output from an empty tree
- Check solution phase, messages and the actual geometric invariant before publishing. A completed solution can still produce overlapping rooms

## [04]-[COMPUTE]

Install Hops through Rhino's Package Manager. On Rhino 9.2 or later for Mac, open Grasshopper and select Solver → Hops → Use local rhino.compute instance. Hops 9.0.2 starts the loopback proxy and manages its workers. [McNeel setup](https://discourse.mcneel.com/t/hops-9-0-2-rhino-compute-now-runs-on-your-mac/225751)

- Send `.gh` and `.ghx` definitions through Hops. Read `/io` for the port contract and export the last solve request when replaying Model Objects
- Evaluate `.ghz` in Grasshopper 2 following [03]. The Compute worker loads classic Grasshopper for its definition endpoint
- Address the proxy, normally port 6500. A remote caller can forward that loopback port over SSH to the licensed Mac
- `/healthcheck` covers the proxy, `/activechildren` can report zero while idle, and `/version` can start Rhino
- If the worker answers directly while the proxy times out, inspect `$TMPDIR/Compute/Logs`
- Compare returned geometry, object IDs, units and attributes against the source

On macOS 27, stock Hops 9.0.2 can miss healthy workers when its listener query sees only its own sockets.

For an independent Linux worker, use McNeel's `rhino-compute` package on Ubuntu Server 24.04 or Amazon Linux 2023 with core-hour billing. [Linux setup](https://developer.rhino3d.com/guides/compute/compute-linux-getting-started/)

## [05]-[SDK_BEHAVIOR]

RhinoCommon, Grasshopper 2, and C++ SDK members answering otherwise than their names or documentation say:

| [INDEX] | [MEMBER]                                    | [ANSWER]                                      | [USE]                                     |
| :-----: | :------------------------------------------ | :-------------------------------------------- | :---------------------------------------- |
|  [01]   | `SpaceMorph.Morph` on a non-NURBS curve     | Line ends move alone, circles collapse        | `ToNurbsCurve` first                      |
|  [02]   | `Curve.IsContinuous` at a closed start      | Always smooth                                 | Test at domain end                        |
|  [03]   | `Sun.Vector`                                | Direction light travels                       | Negated vector as direction to sun        |
|  [04]   | `ScaleValue.Create` on `1:2:3`              | `1:2`, remaining text unreported              | `LengthValue.Create` on tail, same parser |
|  [05]   | `NamedViewTable.RestoreWithAspectRatio`     | Ends Rhino on macOS                           | `Restore`, `RhinoViewport.Size` to ratio  |
|  [06]   | `PlugIn.Id` inside its constructor          | Empty                                         | `GuidAttribute` of the plug-in assembly   |
|  [07]   | `Panels.RegisterPanel`                      | Refused unless public and constructible       | Public Eto control, public constructor    |
|  [08]   | `RhinoOffsetCurveNormal` with parameters    | One per control point, shorter lists overread | Greville points of the curve alone        |
|  [09]   | `ON_MESH_POINT::SetFacePoint`               | Refuses weights off 1 by `ON_ZERO_TOLERANCE`  | Weighted sum of face corners              |
|  [10]   | `CRhinoDisplayBrush`                        | Declared in no header                         | `CRhinoDisplayPipeline_Fill2dDisplayPath` |
|  [11]   | Grasshopper 2 parameter of an unknown type  | Generic parameter                             | Registered type with its own parameter    |
|  [12]   | Empty metadata list of a Grasshopper 2 twig | Throws, as each item needs an entry           | No list                                   |
|  [13]   | `DrawOverlay` by `ViewCaptureSettings`      | Never called                                  | `DrawForeground` while `IsInViewCapture`  |
|  [14]   | `RhinoView.Size` setter                     | Changes nothing on macOS                      | `RhinoViewport.Size` setter               |
|  [15]   | `HostUtils.RegisterDynamicCommand`          | Plain kind, transform and selection lost      | `PlugIn.RegisterCommand`                  |
|  [16]   | `ObjectAttributes.SetDisplayModeOverride`   | `false` on append, `true` on replace          | `GetDisplayModeOverride` read after it    |
