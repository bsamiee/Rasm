// --- [OPERATIONS] ----------------------------------------------------------------------

extension Task where Success == Never, Failure == Never { package static func cancelCurrent() { unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() } } }
