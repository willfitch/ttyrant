import Foundation

/// A vCard with only an email address. Opened, it has the contacts app ask
/// whether to add it, so TTYrant itself needs no access to the contacts.
public enum ContactCard {
    public static func vCard(email: String) -> String {
        ["BEGIN:VCARD", "VERSION:3.0", "N:;;;;", "FN:\(email)", "EMAIL;TYPE=INTERNET:\(email)", "END:VCARD", ""]
            .joined(separator: "\r\n")
    }

    /// Writes the card to a folder of its own in `directory`.
    public static func write(email: String, in directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let folder = directory.appending(path: "ttyrant-contact-\(UUID().uuidString)", directoryHint: .isDirectory)
        try PrivateFiles.createFolder(at: folder)
        let file = folder.appending(path: "Contact.vcf")
        try Data(vCard(email: email).utf8).write(to: file)
        return file
    }
}
