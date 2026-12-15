import CoreData
import Foundation

/// Stable provider ids stored on notes. An id this build doesn't know is kept as is and shown
/// as an unavailable provider, so a note made on another Mac or a newer build never loses it.
enum ProviderID {
    static let appleIntelligence = "apple-intelligence"
    static let claude = "claude-api"
    static let openAI = "openai-api"
    static let codex = "codex"
}

/// The Core Data model for the 3.0 library, built in code because the app compiles with swiftc
/// and has no model compiler step. It follows CloudKit's rules from the start, so 3.1 can mirror
/// the Library configuration without a destructive change: every attribute is optional or has a
/// default, nothing is unique, every relationship is optional with an inverse, and no rule denies
/// a delete. Records in different stores refer to each other by UUID, never by relationship.
///
/// Two configurations:
/// - Library: Note, Folder and AppleNotesExport. Local in 3.0; mirrored to iCloud in 3.1.
/// - Device: SourceRecord, AppleNoteLink and ImportReceipt. Always local to this Mac and never
///   synced, so a source or an Apple Notes id can't reach iCloud by accident.
///
/// Nothing here depends on AppKit, so the same model can serve a later iOS app.
enum LibraryModel {
    /// Bumped whenever the model changes. Changes must stay additive, like CloudKit's production schema.
    static let version = 2
    static let libraryConfiguration = "Library"
    static let deviceConfiguration = "Device"

    /// Attributes holding note text or anything that can quote the source. They are marked for
    /// CloudKit encryption now, because that can't be added once the production schema is promoted.
    static let encryptedAttributes: Set<String> = ["contextText", "interviewJSON", "summaryJSON", "generatedMarkdown", "bodyMarkdown", "sourceText"]

    static let shared: NSManagedObjectModel = make()

    /// The model as it was at `version`, to check that a test library really is that version.
    static func make(version: Int = LibraryModel.version) -> NSManagedObjectModel {
        func attribute(_ name: String, _ type: NSAttributeType, default value: Any? = nil) -> NSAttributeDescription {
            let description = NSAttributeDescription()
            description.name = name
            description.attributeType = type
            description.isOptional = value == nil
            description.defaultValue = value
            if encryptedAttributes.contains(name) { description.allowsCloudEncryption = true }
            return description
        }
        func entity(_ name: String, _ attributes: [NSAttributeDescription]) -> NSEntityDescription {
            let description = NSEntityDescription()
            description.name = name
            description.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
            description.properties = attributes
            return description
        }
        func relate(_ source: NSEntityDescription, _ name: String, to destination: NSEntityDescription, toMany: Bool, deleteRule: NSDeleteRule,
                    inverse inverseName: String, inverseToMany: Bool, inverseDeleteRule: NSDeleteRule) {
            let forward = NSRelationshipDescription(), backward = NSRelationshipDescription()
            forward.name = name; forward.destinationEntity = destination; forward.isOptional = true
            forward.minCount = 0; forward.maxCount = toMany ? 0 : 1; forward.deleteRule = deleteRule
            backward.name = inverseName; backward.destinationEntity = source; backward.isOptional = true
            backward.minCount = 0; backward.maxCount = inverseToMany ? 0 : 1; backward.deleteRule = inverseDeleteRule
            forward.inverseRelationship = backward; backward.inverseRelationship = forward
            source.properties.append(forward); destination.properties.append(backward)
        }

        let note = entity("Note", [
            attribute("id", .UUIDAttributeType),
            attribute("createdAt", .dateAttributeType),
            attribute("updatedAt", .dateAttributeType),
            attribute("deletedAt", .dateAttributeType),
            // The note's date: used for the YYYYMMDD title prefix and for sorting. Stored with
            // where it came from and its time zone, so a rerun or another Mac never changes it.
            attribute("meetingDate", .dateAttributeType),
            attribute("meetingDateSource", .stringAttributeType),
            attribute("meetingTimeZone", .stringAttributeType),
            attribute("sortDate", .dateAttributeType),
            attribute("kind", .stringAttributeType, default: LibraryNote.Kind.summary.rawValue),
            attribute("status", .stringAttributeType, default: LibraryNote.Status.draft.rawValue),
            attribute("contextText", .stringAttributeType),
            attribute("revisionID", .UUIDAttributeType),
            attribute("parentRevisionID", .UUIDAttributeType),
            attribute("recentRevisionIDs", .stringAttributeType),
            attribute("sourceRevisionID", .UUIDAttributeType),
            attribute("summarySourceRevisionID", .UUIDAttributeType),
            attribute("interviewJSON", .stringAttributeType),
            attribute("summaryJSON", .stringAttributeType),
            attribute("generatedMarkdown", .stringAttributeType),
            attribute("bodyMarkdown", .stringAttributeType),
            attribute("providerID", .stringAttributeType),
            attribute("model", .stringAttributeType),
            attribute("usageJSON", .stringAttributeType),
            attribute("importSource", .stringAttributeType),
            attribute("importID", .stringAttributeType),
            // Whether this Mac holds an active source for the note. The text itself lives in the
            // Device store; this flag lets Ready to Summarize be listed without reading it.
            attribute("hasSource", .booleanAttributeType, default: false),
        ])
        let folder = entity("Folder", [
            attribute("id", .UUIDAttributeType),
            attribute("name", .stringAttributeType),
            attribute("sortIndex", .integer64AttributeType, default: 0),
            attribute("createdAt", .dateAttributeType),
        ])
        let export = entity("AppleNotesExport", [
            attribute("id", .UUIDAttributeType),
            attribute("exportedAt", .dateAttributeType),
            attribute("macName", .stringAttributeType),
            attribute("account", .stringAttributeType),
            attribute("folderName", .stringAttributeType),
        ])
        let source = entity("SourceRecord", [
            attribute("sourceID", .UUIDAttributeType),
            attribute("noteID", .UUIDAttributeType),
            attribute("sourceText", .stringAttributeType),
            // The context saved with this source, so recovering it brings back the context it was
            // summarized with, never another source's (such as its speaker names).
            attribute("contextText", .stringAttributeType),
            attribute("sourceRevisionID", .UUIDAttributeType),
            attribute("createdAt", .dateAttributeType),
            attribute("discardedAt", .dateAttributeType),
            // A purged record keeps only its ids and this date, so the source never comes back.
            attribute("purgedAt", .dateAttributeType),
        ])
        let link = entity("AppleNoteLink", [
            attribute("noteID", .UUIDAttributeType),
            attribute("notesID", .stringAttributeType),
            attribute("notesUUID", .stringAttributeType),
            attribute("account", .stringAttributeType),
            attribute("folderName", .stringAttributeType),
            attribute("macID", .stringAttributeType),
            attribute("exportedAt", .dateAttributeType),
            attribute("exportedHash", .stringAttributeType),
            attribute("notesModifiedAt", .dateAttributeType),
            attribute("attachmentCount", .integer64AttributeType, default: 0),
        ])
        // One per imported meeting, by source and meeting id, kept when its note is deleted for
        // good, so a meeting the person deleted is never imported again (version 2).
        let receipt = entity("ImportReceipt", [
            attribute("importKey", .stringAttributeType),
            attribute("noteID", .UUIDAttributeType),
            attribute("createdAt", .dateAttributeType),
        ])
        relate(note, "folder", to: folder, toMany: false, deleteRule: .nullifyDeleteRule,
               inverse: "notes", inverseToMany: true, inverseDeleteRule: .nullifyDeleteRule)
        // One level of folders in 3.0; parent is modelled now so nesting needs no schema change.
        relate(folder, "parent", to: folder, toMany: false, deleteRule: .nullifyDeleteRule,
               inverse: "children", inverseToMany: true, inverseDeleteRule: .nullifyDeleteRule)
        relate(note, "exports", to: export, toMany: true, deleteRule: .cascadeDeleteRule,
               inverse: "note", inverseToMany: false, inverseDeleteRule: .nullifyDeleteRule)

        let model = NSManagedObjectModel()
        let device = version >= 2 ? [source, link, receipt] : [source, link]
        model.entities = [note, folder, export] + device
        model.setEntities([note, folder, export], forConfigurationName: libraryConfiguration)
        model.setEntities(device, forConfigurationName: deviceConfiguration)
        model.versionIdentifiers = ["\(version)"]
        return model
    }
}
