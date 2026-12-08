public import AppKit

// --- [ERRORS] --------------------------------------------------------------------------

public enum SnapshotAppendError<Section: Hashable & Sendable, Item: Hashable & Sendable>: Error {
    case duplicateSection(Section)
    case duplicateItem(Item)
    case missingSection(Section?)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSDiffableDataSourceSnapshot where SectionIdentifierType: Sendable, ItemIdentifierType: Sendable {
    public mutating func appendUniqueSections(
        _ identifiers: [SectionIdentifierType]
    ) throws(SnapshotAppendError<SectionIdentifierType, ItemIdentifierType>) {
        var incoming = Set<SectionIdentifierType>()
        for identifier in identifiers where !incoming.insert(identifier).inserted || indexOfSection(identifier) != nil {
            throw .duplicateSection(identifier)
        }
        appendSections(identifiers)
    }

    public mutating func appendUniqueItems(
        _ identifiers: [ItemIdentifierType],
        toSection section: SectionIdentifierType? = nil,
    ) throws(SnapshotAppendError<SectionIdentifierType, ItemIdentifierType>) {
        guard let destination = section ?? sectionIdentifiers.last else {
            if identifiers.isEmpty { return }
            throw .missingSection(nil)
        }
        guard indexOfSection(destination) != nil else { throw .missingSection(destination) }

        var incoming = Set<ItemIdentifierType>()
        for identifier in identifiers where !incoming.insert(identifier).inserted || sectionIdentifier(containingItem: identifier) != nil {
            throw .duplicateItem(identifier)
        }
        appendItems(identifiers, toSection: destination)
    }
}
