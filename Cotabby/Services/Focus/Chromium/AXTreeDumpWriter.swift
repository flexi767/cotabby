import ApplicationServices
import Foundation
import Logging

/// File overview:
/// Renders the focused AX element plus its ancestors and children to plain text and overwrites
/// `cotabby-ax-dump.txt` in `CotabbyDebugOptions.captureArtifactsDirectory`. This is a developer diagnostic for triaging caret-placement and
/// host-AX-publish issues (primarily Chrome contenteditables), kept out of `FocusSnapshotResolver`
/// so that hot path stays focused on snapshot assembly rather than diagnostic disk I/O.
///
/// The dump only runs with both debug launch arguments, only for Chromium browsers, and is
/// debounced to one write per focused-element identity change so rapid focus/value notifications
/// inside one field don't overwrite the file mid-inspection. Writes are best-effort.
@MainActor
enum AXTreeDumpWriter {
    /// Bundle identifier we automatically dump the AX tree for when `-cotabby-debug` is on.
    /// Chrome's contenteditable surfaces are the source of most caret-placement and host-AX-publish
    /// reports, so the dump exists primarily for triaging those — extend the gate (or replace the
    /// constant) once another bundle needs the same treatment.
    private static let dumpAXBundleIdentifier = "com.google.Chrome"
    /// Last focused-element identifier we wrote to disk. The dump only runs when this changes, so
    /// rapid focus events inside the same field don't repeatedly overwrite the file mid-inspection.
    private static var lastDumpedElementID: String?
    private static let dumpTimestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Writes the AX tree dump for `focusedElement`, but only when capture files were opted into, only
    /// for Chromium browsers, and only when the focused element changed since the last dump
    /// (debounced by element identity). A no-op otherwise.
    static func dumpIfEnabled(
        focusedElement: AXUIElement,
        applicationName: String,
        bundleIdentifier: String,
        focusedElementIdentifier: String
    ) {
        guard CotabbyDebugOptions.isWritingCaptureArtifacts,
              bundleIdentifier == dumpAXBundleIdentifier
                || BrowserAppDetector.isChromiumBrowser(bundleIdentifier: bundleIdentifier),
              lastDumpedElementID != focusedElementIdentifier else {
            return
        }
        lastDumpedElementID = focusedElementIdentifier
        writeAXTreeDump(
            focusedElement: focusedElement,
            app: applicationName,
            bundle: bundleIdentifier
        )
    }

    /// The web area holding `element` (or `element` itself), looking up to 60 ancestors.
    private static func webArea(containing element: AXUIElement) -> AXUIElement? {
        var climb = element
        for _ in 0..<60 {
            if AXHelper.stringValue(for: kAXRoleAttribute as CFString, on: climb) == "AXWebArea" { return climb }
            guard let parent = AXHelper.parentElement(of: climb) else { break }
            climb = parent
        }
        return nil
    }

    /// Renders the focused element plus its ancestors and children to plain text and overwrites
    /// `cotabby-ax-dump.txt` in the captures folder. The file is overwritten so the user (or an AI debugger)
    /// always inspects the latest snapshot at a stable path.
    ///
    /// Writes are best-effort: a failed disk write is logged through `CotabbyLogger.focus` and
    /// does not propagate, since AX dumping is purely diagnostic.
    private static func writeAXTreeDump(focusedElement: AXUIElement, app: String, bundle: String) {
        let timestamp = Self.dumpTimestampFormatter.string(from: Date())
        var out = "========== AX TREE DUMP ==========\n"
        out += "Timestamp: \(timestamp)\n"
        out += "App: \(app) (\(bundle))\n\n"

        out += "-- Focused + ancestors --\n"
        var ancestors: [AXUIElement] = [focusedElement]
        var currentElement = focusedElement
        for _ in 0..<3 {
            guard let parent = AXHelper.parentElement(of: currentElement) else { break }
            ancestors.append(parent)
            currentElement = parent
        }
        for (offset, element) in ancestors.enumerated().reversed() {
            let indent = String(repeating: "  ", count: ancestors.count - 1 - offset)
            out += describeNode(element, indent: indent)
        }

        out += "\n-- Children (depth 6) --\n"
        dumpChildrenRecursive(of: focusedElement, into: &out, indent: "", depth: 0)

        // The form around the field: neighbouring inputs and their labels, which the ancestor chain
        // above does not show. Only fields and text, to keep the dump readable.
        var formRoot = focusedElement
        for _ in 0..<5 {
            guard let parent = AXHelper.parentElement(of: formRoot) else { break }
            formRoot = parent
        }
        out += "\n-- Form context (fields and text within 5 ancestors) --\n"
        dumpFormContext(of: formRoot, into: &out, depth: 0, budget: 400)

        // The whole page's fields and text, from the web area: what a page-level feature (such as
        // reading the vehicle on an offer page) can rely on, and how it is labelled.
        if let webArea = webArea(containing: focusedElement) {
            out += "\n-- Page (fields and text in the web area) --\n"
            dumpFormContext(of: webArea, into: &out, depth: 0, budget: 400)
        }

        out += "========== END DUMP ==========\n"

        guard let folderURL = CotabbyDebugOptions.captureArtifactsDirectory else {
            CotabbyLogger.focus.error("AX dump skipped: no Library directory available")
            return
        }
        let targetURL = folderURL.appendingPathComponent("cotabby-ax-dump.txt", isDirectory: false)
        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            try out.write(to: targetURL, atomically: true, encoding: .utf8)
            CotabbyLogger.focus.debug(
                "Wrote AX dump",
                metadata: [
                    "path": .string(targetURL.path),
                    "bundle": .string(bundle)
                ]
            )
        } catch {
            CotabbyLogger.focus.error(
                "Failed to write AX dump: \(error.localizedDescription)",
                metadata: ["path": .string(targetURL.path)]
            )
        }
    }

    private static func dumpChildrenRecursive(
        of element: AXUIElement,
        into out: inout String,
        indent: String,
        depth: Int
    ) {
        guard depth < 6 else { return }
        let children = AXHelper.childElements(of: element)
        for (offset, child) in children.prefix(20).enumerated() {
            out += describeNode(child, indent: "\(indent)[\(offset)] ")
            dumpChildrenRecursive(of: child, into: &out, indent: indent + "  ", depth: depth + 1)
        }
        if children.count > 20 {
            out += "\(indent)  ...+\(children.count - 20) more\n"
        }
    }

    private static func dumpFormContext(of element: AXUIElement, into out: inout String, depth: Int, budget: Int) {
        guard depth < 40, out.count < 400_000 else { return }
        for child in AXHelper.childElements(of: element).prefix(budget) {
            let role = AXHelper.stringValue(for: kAXRoleAttribute as CFString, on: child) ?? "?"
            if ["AXTextField", "AXTextArea", "AXStaticText", "AXComboBox", "AXPopUpButton"].contains(role) {
                out += describeLabels(child, indent: String(repeating: "  ", count: depth) + role + " ")
            }
            dumpFormContext(of: child, into: &out, depth: depth + 1, budget: budget)
        }
    }

    /// Role-independent naming: what a field is called (title, description, placeholder, linked
    /// label, DOM id) and what it holds.
    private static func describeLabels(_ element: AXUIElement, indent: String) -> String {
        var parts: [String] = []
        for attribute in ["AXTitle", "AXDescription", "AXPlaceholderValue", "AXDOMIdentifier", "AXValue"] {
            if let text = AXHelper.stringValue(for: attribute as CFString, on: element), !text.isEmpty {
                parts.append("\(attribute)=\"\(text.prefix(60))\"")
            }
        }
        return parts.isEmpty ? "" : indent + parts.joined(separator: " ") + "\n"
    }

    private static func describeNode(_ element: AXUIElement, indent: String) -> String {
        let role = AXHelper.stringValue(for: kAXRoleAttribute as CFString, on: element) ?? "?"
        let subrole = AXHelper.stringValue(for: kAXSubroleAttribute as CFString, on: element)
        let attributes = Set(AXHelper.attributeNames(on: element))
        let parameterizedAttributes = Set(AXHelper.parameterizedAttributeNames(on: element))

        var summary = "\(indent)\(role)"
        if let subrole { summary += " (\(subrole))" }
        summary += "\n"

        if let frame = AXHelper.rectValue(for: "AXFrame" as CFString, on: element) {
            let cocoa = AXHelper.cocoaRect(fromAccessibilityRect: frame)
            summary += "\(indent)  frame(AX): \(fmt(frame))  frame(cocoa): \(fmt(cocoa))\n"
        }

        if attributes.contains(kAXValueAttribute as String),
            let text = AXHelper.stringValue(for: kAXValueAttribute as CFString, on: element) {
            let previewText = text.count > 80 ? String(text.prefix(80)) + "…" : text
            summary += "\(indent)  value: " +
                "\"\(previewText.replacingOccurrences(of: "\n", with: "\\n"))\" " +
                "(len=\(text.count))\n"
        }

        if let range = AXHelper.rangeValue(for: kAXSelectedTextRangeAttribute as CFString, on: element) {
            summary += "\(indent)  selection: loc=\(range.location) len=\(range.length)\n"

            if parameterizedAttributes.contains(kAXBoundsForRangeParameterizedAttribute as String) {
                let boundsRect = AXHelper.parameterizedRectValue(
                    for: kAXBoundsForRangeParameterizedAttribute as CFString,
                    range: NSRange(location: range.location, length: 0),
                    on: element
                )
                if let boundsRect, !boundsRect.isEmpty {
                    summary += "\(indent)  BoundsForRange(loc,0): \(fmt(boundsRect))\n"
                } else {
                    summary += "\(indent)  BoundsForRange(loc,0): FAILED\n"
                }
            }
        }

        if let markerRect = AXHelper.textMarkerCaretRect(on: element), !markerRect.isEmpty {
            summary += "\(indent)  TextMarkerCaret: \(fmt(markerRect))\n"
        }

        if let isEditable = AXHelper.boolValue(for: "AXEditable" as CFString, on: element) {
            summary += "\(indent)  editable: \(isEditable)\n"
        }

        let childCount = AXHelper.childElements(of: element).count
        if childCount > 0 { summary += "\(indent)  children: \(childCount)\n" }

        return summary
    }

    private static func fmt(_ rect: CGRect) -> String {
        String(format: "(%.0f, %.0f, %.0f×%.0f)", rect.origin.x, rect.origin.y, rect.width, rect.height)
    }
}
