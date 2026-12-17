import AppKit
import APIKit

@MainActor
enum APITokenClipboard {
    static func token() throws -> String {
        try APIFiles(root: AppSettings.dataRoot).loadOrCreateToken()
    }

    static func copy(_ value: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    }
}
