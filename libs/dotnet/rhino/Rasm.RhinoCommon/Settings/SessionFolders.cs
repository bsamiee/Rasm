using System.Reflection;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;

namespace Rasm.RhinoCommon.Settings;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SessionFolders {
    extension(Session) {
        public static Fin<FolderPath> PackageFolder
            => (Session.PlugIn.Bind(static plugIn => FolderOf(plugIn.Assembly)) | Session.Assembly.Bind(FolderOf))
                .Bind(static folder => string.Equals(Path.GetFileName(folder.To()), "lib", StringComparison.OrdinalIgnoreCase)
                    ? Conversions.Required(Path.GetDirectoryName(folder.To()), subject: folder).Bind(FolderPath.From)
                    : folder);

        public static Fin<FolderPath> SettingsFolder
            => Session.PlugIn.Bind(static plugIn => Conversions.Present(plugIn.SettingsDirectory).ToFin(Fault.Of(RhinoReason.Missing, plugIn)).Bind(FolderPath.From));
    }

    private static Fin<FolderPath> FolderOf(Assembly assembly) => FilePath.From(assembly.Location).Map(static file => file.Folder);
}
