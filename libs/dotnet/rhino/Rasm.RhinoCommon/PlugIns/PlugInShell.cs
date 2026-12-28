using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.FileIO;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class PlugInShell {
    public static PlugInBody PlugIn<TDefinition>(PlugIn host, HostMembers members, Seq<Registration> registered) where TDefinition : IDefined<PlugInDefinition>
        => new(host, typeof(TDefinition).Assembly, TDefinition.Definition, members, registered);

    public static (PlugInBody PlugIn, Func<FileReadOptions, FileTypeList> AddFileTypes, Action<nint, string, string> DisplayOptionsDialog,
        Func<string, int, RhinoDoc, FileReadOptions, bool> ReadFile) Import<TDefinition>(
        FileImportPlugIn host, HostMembers members, Func<RhinoDoc, string, string> makeReferenceTableName, Seq<Registration> registered)
        where TDefinition : IDefined<FileDefinition<FileReadOptions>> {
        FileTypes<FileReadOptions> types = FileTypes<FileReadOptions>.Bind<TDefinition>(host, members, registered);
        return (types.PlugIn, types.AddFileTypes, types.DisplayOptionsDialog,
            (filename, index, doc, options) => types.Run(filename, index, doc, options, name => makeReferenceTableName(doc, name)) is WriteFileResult.Success);
    }

    public static (PlugInBody PlugIn, Func<FileWriteOptions, FileTypeList> AddFileTypes, Action<nint, string, string> DisplayOptionsDialog,
        bool ShouldDisplayOptionsDialog, Func<string, int, RhinoDoc, FileWriteOptions, WriteFileResult> WriteFile) Export<TDefinition>(
        FileExportPlugIn host, HostMembers members, Seq<Registration> registered) where TDefinition : IDefined<FileDefinition<FileWriteOptions>> {
        FileTypes<FileWriteOptions> types = FileTypes<FileWriteOptions>.Bind<TDefinition>(host, members, registered);
        return (types.PlugIn, types.AddFileTypes, types.DisplayOptionsDialog, types.HasDialogs,
            (filename, index, doc, options) => types.Run(filename, index, doc, options, identity));
    }

    public static (PlugInBody PlugIn, DigitizerBody Digitizer) Digitizer<TDefinition>(DigitizerPlugIn host, HostMembers members, Seq<Registration> registered)
        where TDefinition : IDefined<DigitizerDefinition> {
        DigitizerDefinition definition = TDefinition.Definition;
        PlugInBody plugIn = new(host, typeof(TDefinition).Assembly, definition.PlugIn, members, registered);
        return (plugIn, new DigitizerBody(definition, host, plugIn.Owner));
    }

    public static SkinBody Skin<TDefinition>(Skin host, SkinMembers members) where TDefinition : IDefined<SkinDefinition> => new(host, typeof(TDefinition).Assembly, TDefinition.Definition, members);
}
