import SwiftUI

/// The Help menu's reference sheet: query syntax, source filters, keyboard
/// shortcuts and mouse gestures.
struct HelpView: View {
    var body: some View {
        Form {
            Section("Query syntax") {
                row("word word", "both words must match (implicit AND)")
                row("word1 | word2", "either matches (OR)")
                row("!word", "exclude matches (also works on filters, e.g. !ext:pdf)")
                row("report", "case-insensitive substring of the file name")
                row("^report  report$", "name starts with / ends with")
                row("*.pdf  IMG_?", "wildcards: * any run, ? one character")
                row("\"annual report.pdf\"", "exact whole-name match")
                row("ext:pdf;docx", "one or more extensions")
                row("audio: video: pic: doc: exe: folder:", "built-in categories")
                row("is:dir  is:file", "type filter")
                row("in:folder  path:folder", "directory path contains folder")
                row("projects/ report", "folder scope plus optional name term")
                row("size:>100mb  size:<1kb", "size comparison (b/kb/mb/gb/tb, 1024-based)")
                row("dm:today  dm:thisweek  dm:>2026-01-01", "modified date range (local time, weeks start Monday)")
                row("regex:^report.*pdf", "POSIX extended regular expression")
                row("case:REPORT  case:off", "case-sensitive search; case:off resets")
            }

            Section("Source filters") {
                row("local:", "local Mac files only (matches Source: Local)")
                row("smb:", "SMB share files only (matches Source: SMB)")
                row("!local:  !smb:", "same as smb: / local: respectively")
                row("local: smb:", "nothing — both sources excluded")
                row("Source column", "shows Local or SMB; click its header to sort")
            }

            Section("Keyboard shortcuts") {
                row("⌥⌘Space", "show or hide Fav from anywhere")
                row("Esc", "hide Fav (closes Quick Look too)")
                row("↓ (in search field)", "move focus into the results list")
                row("↑ / ↓", "move selection (⇧ extends; ⌘/⇧-click works too)")
                row("Page Up / Page Down", "jump through results")
                row("Space", "Quick Look preview; Space or Esc closes")
                row("Return  /  ⌘O", "open selected file")
                row("⌘R  or  ⌘↩", "reveal in Finder")
                row("⌘⌥C", "copy selected path(s)")
                row("⌘⌫", "move to Trash (confirms permanent delete on SMB shares)")
                row("⌘C / ⌘V / ⌥⌘V", "copy files / paste / move item here")
                row("⌘A", "select all results")
                row("⌘Y", "Quick Look from the menu")
                row("⌘,", "open Settings")
                row("⌘?", "this help")
                row("type while in list", "keystrokes go back to the search field")
            }

            Section("Mouse, columns and files") {
                row("Click column header", "sort by that column; click again to reverse")
                row("Drag column divider", "resize a column (widths are remembered)")
                row("Drag a row", "drag the file out to Finder or another app")
                row("Right-click a row", "Open, Quick Look, Reveal, Copy, Paste, Move, Copy Path, Move to Trash")
                row("Double-click a row", "open the file")
            }
        }
        .formStyle(.grouped)
        .frame(width: 640, height: 660)
    }

    private func row(_ keys: String, _ description: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(keys)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 250, alignment: .leading)
            Text(description)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
