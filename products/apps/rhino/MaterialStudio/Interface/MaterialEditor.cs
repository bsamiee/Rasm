using MaterialStudio.Files;
using MaterialStudio.Viewport;
using Rasm.Imaging.Materials;
using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
using Rhino.Render;
using System.Globalization;

namespace MaterialStudio.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MaterialEditor {
    internal static StateScope<MaterialCatalog, MaterialFinish> Finish { get; } = new(static catalog => catalog.Finish) {
        Write = Some<Func<MaterialCatalog, MaterialFinish, Fin<MaterialCatalog>>>(static (catalog, finish) =>
            catalog with { Sample = Some<MaterialAppearance>(finish) }),
    };

    // --- [SELECTION]

    internal static Rasm.Skia.Interfaces.Operation<MaterialCatalog> Sample { get; } = Row.Run<MaterialCatalog>("Sample", static catalog => catalog.Sampled) with {
        Help = "Pick a surface to inspect its assigned material, including face overrides.",
    };

    internal static Rasm.Skia.Interfaces.Operation<MaterialCatalog> Follow { get; } = Row.Run<MaterialCatalog>("Edit Selection", static catalog => catalog.Follow) with {
        Shown = static catalog => catalog.Assigned.IsSome,
        Help = "Follow the material shared by selected objects and faces.",
    };

    internal static Rasm.Skia.Interfaces.Operation<MaterialCatalog> Apply { get; } = Row.Run<MaterialCatalog>("Apply", static catalog => catalog.WithSample(catalog.Apply)) with {
        Shown = static catalog => catalog.CanAssign,
        Help = "Assign this material to the selected objects and faces.",
        Emphasis = Emphasis.Primary,
    };

    internal static Field<MaterialCatalog, bool> Preview { get; } = Row.Of(static (MaterialCatalog catalog) => catalog.Setup.Preview) with {
        Shown = static catalog => !catalog.Targets.IsEmpty && !catalog.OnSelection,
        Help = "Try this material on selected objects and faces before applying it.",
    };

    internal static Field<MaterialCatalog, bool> Original { get; } = Row.Of(static (MaterialCatalog catalog) => catalog.Setup.Original) with {
        Control = ControlForm.Momentary,
        Keys = Some<Shortcut>(new Shortcut.Held('\\') { Modifiers = KeyModifiers.None }),
        Help = "Hold to see the selection without the preview.",
        Shown = static catalog => !catalog.Targets.IsEmpty && catalog.Setup.Preview,
    };

    internal static Field<MaterialCatalog, bool> Measure { get; } = Row.Of(static (MaterialCatalog catalog) => catalog.Setup.Measure) with {
        Name = "Adjust Repeat",
        Shown = static catalog => !catalog.Targets.IsEmpty && catalog.Finish.Exists(static finish => !finish.IsMapped)
            && (catalog.Setup.Preview || catalog.OnSelection),
        Help = "Drag the corner on the first selected face or object to size and rotate one repeat.",
    };

    internal static Group<MaterialCatalog> Place { get; } = new(
        Row.Run<MaterialCatalog>("Pick Object", static catalog => catalog.WithSample(sample => catalog.Pointed(sample, face: false))),
        Row.Run<MaterialCatalog>("Pick Face", static catalog => catalog.WithSample(sample => catalog.Pointed(sample, face: true))),
        Row.Run<MaterialCatalog>("Current Layer", static catalog => catalog.WithSample(catalog.ApplyToLayer)) with {
            Help = "Assign to the current layer. Objects set to By Layer inherit the material.",
        },
        Row.Run<MaterialCatalog>("Ground Plane", static catalog => catalog.WithSample(sample =>
            catalog.Store(sample, Some<MaterialTarget>(new MaterialTarget.Ground())))) with {
            Help = "Set the ground material and keep Rhino’s ground plane settings.",
        }) { Name = "Apply To" };

    // --- [MODEL]

    private static readonly Rasm.Skia.Interfaces.Operation<MaterialCatalog> s_open = Row.Run<MaterialCatalog>("Open", static catalog => MaterialDelivery.Browse(catalog)) with {
        Help = "Open a design, Rhino material, material EXR, exported MaterialX texture set, or texture ZIP.",
    };

    private static readonly Rasm.Skia.Interfaces.Operation<MaterialCatalog> s_maps = Row.Run<MaterialCatalog>("From Maps", static catalog => TextureImport.Browse(catalog)) with {
        Help = "Build a physically based material from texture files.",
    };

    private static readonly Rasm.Skia.Interfaces.Operation<MaterialCatalog> s_rhino = Row.Run<MaterialCatalog>("Rhino Materials",
        static catalog => Contents.ShowMaterials(catalog.Document, catalog.Subject.Map(static entry => entry.Id).ToSeq()));

    internal static string Selection(MaterialCatalog catalog)
        => catalog.Targets switch {
            [] => "Select an object or face in Rhino",
            var targets => string.Join(" · ", targets.GroupBy(static target => target.Surface.Face.IsSet)
                .Select(static group => (group.Key, group.Count()) switch {
                    (false, 1) => "1 object",
                    (true, 1) => "1 face",
                    (false, var count) => string.Create(CultureInfo.CurrentCulture, $"{count} objects"),
                    (true, var count) => string.Create(CultureInfo.CurrentCulture, $"{count} faces"),
                })),
        };

    internal static Tool<MaterialCatalog> Model { get; } = new("Model",
        new Group<MaterialCatalog>(
            Row.Run<MaterialCatalog>("New PBR", static catalog =>
                IO.lift(static () => new PhysicalMaterial()).Bind(material => catalog.Draft(material)).OnMainThread),
            s_maps, s_open),
        new Group<MaterialCatalog>(
            Row.Run<MaterialCatalog>("Assign Current Material", static catalog => catalog.Subject
                .Map(entry => catalog.AssignNative(entry.Id)).ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialEntry)))) with {
                Shown = static catalog => catalog.Subject.IsSome && catalog.CanAssign,
            },
            Row.Run<MaterialCatalog>("Make PBR Copy", static catalog => catalog.Subject.Map(catalog.AsPhysical)
                .ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialEntry)))) with {
                Shown = static catalog => catalog.Subject.Exists(static entry => !entry.Editable),
            }),
        MaterialGallery.Document,
        new Group<MaterialCatalog>(
            s_rhino,
            Row.Run<MaterialCatalog>("Object Properties", static catalog => new HostPanel(Rhino.UI.PanelIds.ObjectProperties).Show(catalog.Document)) with {
                Help = "Choose Texture Mapping in Object Properties to inspect the current channels.",
                Shown = static catalog => !catalog.Targets.IsEmpty,
            },
            Row.Run<MaterialCatalog>("Use HDR or EXR Environment", static catalog => MaterialDelivery.Environment(catalog.Document)),
            Row.Run<MaterialCatalog>("Edit Environments", static catalog => new HostPanel(Rhino.UI.PanelIds.Environment).Show(catalog.Document))) {
            Name = "Rhino and lighting", Folded = true,
        }) {
        Actions = [Sample, Follow],
    };

    // --- [EDITING]

    internal static Tool<MaterialCatalog> Edit { get; } = new("Edit", [
        new Group<MaterialCatalog>(MaterialGallery.Surface,
            Row.Of(Property.Of(static (MaterialCatalog catalog) => catalog.Setup.View) with {
                Domain = static _ => new Domain<material_view_flags>.Offered([material_view_flags.whole, material_view_flags.grazing,
                    material_view_flags.macro, material_view_flags.sphere, material_view_flags.cube]),
            }) with {
                Face = static (_, view) => new Item<material_view_flags>(MaterialForm.Titled(view.ToString())),
                Shown = static catalog => catalog.Finish.IsSome,
            },
            Row.Of<MaterialCatalog, string>("Name", static catalog => Some(catalog.Title), static (catalog, name) =>
                catalog with { Name = Conversions.Present(name.Trim()) }),
            Preview with { Name = "Preview on selection" },
            Row.Run<MaterialCatalog>("Select Uses", static catalog => catalog.Subject
                .Map(entry => Placement.SelectUses(catalog.Document, entry)).ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialEntry)))) with {
                Shown = static catalog => catalog.Subject.IsSome,
                Help = "Select the objects and face overrides that use this material, including assignments by layer.",
            },
            Row.Run<MaterialCatalog>("Make a Copy", static catalog => catalog.WithSample(sample => catalog.Draft(sample, Some(catalog.Title)))) with {
                Shown = static catalog => catalog.Subject.IsSome,
                Help = "Edit a draft independently of the shared material.",
            },
            Row.Run<MaterialCatalog>("Add to Model", static catalog => catalog.WithSample(sample => catalog.Store(sample))) with { Shown = static catalog => catalog.Subject.IsNone },
            Row.Run<MaterialCatalog>("Edit Source Design", static catalog => catalog.Physical.Bind(static material => material.Original)
                .Map(finish => catalog.Draft(finish, catalog.Name)).ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))) with {
                Shown = static catalog => catalog.Physical.Exists(static material => material.Original.IsSome),
                Help = "Make an editable draft of the design used to bake this material.",
            },
            Row.Run<MaterialCatalog>("Refresh Images", static catalog => catalog.Refresh) with {
                Shown = static catalog => catalog.Finish.Exists(static finish => !finish.Design.Images.IsEmpty),
            }),
        PhysicalEditor.Surface,
        PhysicalEditor.Maps,
        DesignMaterial.Mapping.Under(Finish),
        new Group<MaterialCatalog>([
            Row.Of(Property.Of(static (MaterialCatalog catalog) => catalog.Setup.Placement) with {
                Domain = static _ => new Domain<TextureMappingType>.Offered([TextureMappingType.None, TextureMappingType.OcsMapping,
                    TextureMappingType.SurfaceParameters, TextureMappingType.PlaneMapping, TextureMappingType.BoxMapping]),
            }) with {
                Name = "At pick point",
                Face = static (_, value) => new Item<TextureMappingType>(value switch {
                    TextureMappingType.OcsMapping => "Align object frame",
                    TextureMappingType.SurfaceParameters => "Surface UV",
                    TextureMappingType.PlaneMapping => "Planar",
                    TextureMappingType.BoxMapping => "Box",
                    _ => "Keep mapping",
                }),
                Shown = static catalog => catalog.HasMaps,
                Help = "Project from the picked point. A face gets a separate channel. Frame alignment on a face uses box projection.",
            },
            Row.Of(static (MaterialCatalog catalog) => catalog.Setup.SizeAtPick) with {
                Name = "Size with second point",
                Shown = static catalog => catalog.HasMaps && catalog.Setup.Placement is TextureMappingType.PlaneMapping or TextureMappingType.BoxMapping or TextureMappingType.OcsMapping,
            },
            Row.Of(static (MaterialCatalog catalog) => catalog.Setup.KeepFaces) with { Name = "Keep face overrides" },
            Measure, .. Place.Rows,
            Row.Run<MaterialCatalog>("Assign Native PBR", static catalog => catalog.WithFinish(catalog.ApplyPhysical)) with {
                Shown = static catalog => catalog.Finish.IsSome && !catalog.Targets.IsEmpty,
                Help = "Assign a baked copy. Enable PBR displacement for adaptive relief in Rendered and Raytraced views.",
            },
            Row.Run<MaterialCatalog>("Displace Object Mesh", static catalog => catalog.WithFinish(catalog.Displace)) with {
                Shown = static catalog => catalog.Finish.Exists(static finish => !finish.Displacement) && !catalog.Targets.IsEmpty
                    && catalog.Targets.ForAll(static target => !target.Surface.Face.IsSet),
                Help = "Apply the height map to whole objects, including in Shaded view. Avoid combining with PBR displacement.",
            }]) { Name = "Placement" },
        .. PhysicalEditor.Details,
        MaterialForm.Steps.Under<MaterialFinish>(static finish => Some(finish.Design),
            static (finish, design) => finish with { Design = design }).Under(Finish),
    ]) {
        Shown = static catalog => catalog.Sample.IsSome,
        Actions = [Follow with { Shown = static catalog => catalog.Assigned.IsSome && !catalog.Following }, Apply],
    };

    // --- [EXCHANGE]

    internal static Interface<MaterialCatalog> Definition { get; } = new(Model,
        new Tool<MaterialCatalog>("Library", MaterialGallery.Presets) {
            Help = "Hover to try a surface on selected objects and faces. Open a tile to make an editable draft.",
            Actions = [s_open, s_maps, s_rhino],
        },
        Edit,
        new Tool<MaterialCatalog>("Export",
            new Group<MaterialCatalog>(
                Row.Run<MaterialCatalog>("Save Design", static catalog => catalog.WithFinish(finish => MaterialDelivery.Save(catalog.Document, finish))) with {
                    Help = "Save the editable stages and relative image paths as JSON. Object placement stays in Rhino.",
                    Shown = static catalog => catalog.Finish.IsSome,
                },
                Row.Run<MaterialCatalog>("Save Rhino Material", static catalog => catalog.WithSample(sample =>
                    MaterialDelivery.Library(catalog.Document, catalog.Content(sample)))) with {
                    Help = "Save the editable material and its images in a Rhino material library file.",
                },
                Row.Run<MaterialCatalog>("Save Baked Rhino PBR", static catalog => catalog.WithFinish(finish =>
                    MaterialDelivery.Library(catalog.Document, catalog.Baked(finish)))) with {
                    Help = "Bake a portable Rhino material with embedded textures. Procedural stages become fixed maps.",
                    Shown = static catalog => catalog.Finish.IsSome,
                }) { Name = "Material", Shown = static catalog => catalog.Sample.IsSome },
            new Group<MaterialCatalog>(
                Row.Of(Property.Of(static (MaterialCatalog catalog) => catalog.Setup.Texels) with {
                    Domain = static _ => new Domain<int>.Measured(Scale.Count.Above(1d)),
                }) with {
                    Name = "Pixels per side",
                    Presets = [("1K", 1024), ("2K", 2048), ("4K", 4096), ("8K", 8192)],
                }),
            new Group<MaterialCatalog>(
                Row.Run<MaterialCatalog>("All Channels · EXR", static catalog => catalog.WithFinish(finish =>
                    MaterialDelivery.Archive(catalog.Document, finish, catalog.Setup.Texels))) with {
                    Help = "Write a multipart EXR with all channels, independent of the chosen packing profile.",
                },
                Row.Of(Property.Of(static (MaterialCatalog catalog) => catalog.Setup.Profile) with {
                    Domain = static _ => new Domain<TextureProfile>.Offered(toSeq(TextureProfile.Listed.Values.OrderBy(static profile => profile.Name, StringComparer.Ordinal)).Strict()),
                }) with {
                    Name = "Texture packing",
                    Face = static (_, profile) => new Item<TextureProfile>(profile.Name) { Note = Some(string.Join(", ", profile.Files.Map(static file => file.Suffix))) },
                },
                Row.Run<MaterialCatalog>("MaterialX and PNGs", static catalog => catalog.WithFinish(finish =>
                    MaterialDelivery.Pack(catalog.Document, finish, catalog.Setup.Texels, catalog.Setup.Profile))) with {
                    Help = "Write the profile’s maps as quantized PNGs and preserve uniform OpenPBR values in the MaterialX document.",
                },
                Row.Run<MaterialCatalog>("Rhino Texture ZIP", static catalog => catalog.WithFinish(finish =>
                    MaterialDelivery.Zip(catalog.Document, finish, catalog.Setup.Texels))) with {
                    Help = "Separate PNG maps for Rhino’s Create Physically Based Material from Texture Files command.",
                }) {
                Name = "Repeatable tile",
                Help = "Bake at the current repeat width. These maps exclude object transforms and mesh modifiers.",
                Shown = static catalog => catalog.Finish.IsSome,
            },
            new Group<MaterialCatalog>(
                Row.Of(static (MaterialCatalog catalog) => catalog.Setup.Side),
                Row.Run<MaterialCatalog>("Bake Object Textures", static catalog =>
                    MaterialDelivery.ObjectTextures(catalog.Document, catalog.Setup.Texels, catalog.Setup.Side)) with {
                    Help = "Pick a front face to use its material in the object's texture space. Saves a JSON manifest, Rhino material and mapped textures.",
                }) { Name = "Mapped object" })) {
        Switcher = new Arrangement.Tabs(),
        Panel = Some(MaterialLayout.Panel),
        Panes = [MaterialLayout.Context],
        Commands = [Original],
        Hide = Some<Shortcut>(new Shortcut.Pressed('/') { Modifiers = KeyModifiers.None }),
        Search = Some<Shortcut>(new Shortcut.Pressed('f')),
        SearchArrangement = Some<Arrangement>(MaterialGallery.Tiles),
        Dropped = Some(MaterialDelivery.Dropped),
        Theme = MaterialLayout.Appearance,
    };
}
