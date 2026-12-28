namespace Rasm.Materials.Metal;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaterialRefusals {
    extension(MaterialRefusal) {
        internal static unsafe Option<Error> Of(material_error* error) {
            MaterialRefusal subject = new(MaterialLibrary.Text(error->place));
            Option<Error> cause = Some(Error.New(MaterialLibrary.Text(error->message)));
            return error->refusal switch {
                material_refusal.none => None,
                material_refusal.malformed => Refused(MaterialReason.Malformed, subject),
                material_refusal.absent => Refused(MaterialReason.Absent, subject),
                material_refusal.unknown => Refused(MaterialReason.Unknown, subject),
                material_refusal.unfit => Refused(MaterialReason.Unfit, subject),
                material_refusal.outside => Refused(MaterialReason.Outside, subject with { Limits = (error->least, error->most) }),
                material_refusal.repeated => Refused(MaterialReason.Repeated, subject),
                material_refusal.circular => Refused(MaterialReason.Circular, subject),
                material_refusal.approved => Refused(MaterialReason.Approved, subject),
            };

            Option<Error> Refused(MaterialReason reason, MaterialRefusal about) => Some<Error>(Fault.Of(reason, about, inner: cause));
        }
    }
}
