import AppKit
import CoreImage

/// What was on the screen when the person sent what they said to iterate with ⏎ (README,
/// "Speaking"): the app in front, its window's title, a browser's page, the selected text, and a
/// picture of the display. It goes with the input (`device/input-submitted`'s `context`, the
/// picture as one of its files), so that the agent knows what "this" is, as the Pebble ring's notes
/// carry where Jonas was.
///
/// Only inside the Mac's sharing switches: nothing while all sharing is paused; the app, the window
/// and the selection only when "Window text" (`Shareable.accessibility`) is not Off and macOS gave
/// Accessibility; the picture only when that display is not Off and macOS gave Screen Recording.
/// The window of an app that `ExcludeList` names (a password manager) is never read, and a picture
/// leaves its windows out. Each read is bounded: the whole is given up after `most` seconds.
struct SpeakingContext: Sendable {
    /// `app`, `title`, `url`, `selection`: each only when there is one.
    var fields: [String: String] = [:]
    /// A JPEG of the display, on this Mac, to go up as a file of the input.
    var picture: URL?

    /// The longest wait for the whole context, so that a busy app never holds an input.
    static let most: Double = 1.5
    /// The most characters of the selected text.
    static let selectionMost = 2_000
    /// Where the pictures wait until their input went (`MindInput.folder`).
    static let folder = MindInput.folder.appendingPathComponent("context")

    /// Starts taking the context now, at ⏎: the app in front is the one the person was in.
    @MainActor
    static func take() -> Task<SpeakingContext, Never> {
        guard !SharingPause.isOn else { return Task { SpeakingContext() } }
        let readsWindow = Shareable.accessibility.sharing != .off && Permission.accessibility.isGranted
        let app = readsWindow ? Accessibility.App.front : nil
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
        let display = screen.flatMap { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
        let picturesDisplay = display.flatMap { id -> CGDirectDisplayID? in
            Shareable.display((id: id, name: screen?.localizedName ?? "")).sharing != .off && Permission.screenRecording.isGranted ? id : nil
        }
        return Task { @MainActor in
            async let window = Self.window(of: app)
            async let picture = Self.picture(of: picturesDisplay)
            var context = SpeakingContext()
            if let app, app.pid != ProcessInfo.processInfo.processIdentifier, let name = app.name { context.fields["app"] = name }
            for (key, value) in await window { context.fields[key] = value }
            context.picture = await picture
            return context
        }
    }

    /// The window's title, a browser's page and the selected text, read on the Accessibility queue.
    private static func window(of app: Accessibility.App?) async -> [String: String] {
        guard let app, !app.isExcluded, app.pid != ProcessInfo.processInfo.processIdentifier else { return [:] }
        let read = Task {
            try? await Accessibility.read { () -> [String: String] in
                var fields: [String: String] = [:]
                let (title, url) = Accessibility.window(of: app)
                if let title, !title.isEmpty { fields["title"] = String(title.prefix(200)) }
                if let url, url.hasPrefix("http://") || url.hasPrefix("https://") { fields["url"] = String(url.prefix(2_000)) }
                let element = AXUIElementCreateApplication(app.pid)
                if let focused = Accessibility.attribute(element, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID(),
                    // The type was checked on the line above.
                    let selected = Accessibility.attribute(focused as! AXUIElement, kAXSelectedTextAttribute) as? String,
                    !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                {
                    fields["selection"] = String(selected.prefix(selectionMost))
                }
                return fields
            }
        }
        return await bounded(read) ?? [:]
    }

    /// A JPEG of the display, at most 1,600 pixels wide, written for the upload.
    private static func picture(of display: CGDirectDisplayID?) async -> URL? {
        guard let display else { return nil }
        let take = Task { () -> URL? in
            guard let image = try? await Screen.image(of: display, maxWidth: 1_600),
                let jpeg = Snapshot.jpeg(of: CIImage(cgImage: image), maxWidth: 1_600)
            else { return nil }
            let url = folder.appendingPathComponent("\(UUID().uuidString.lowercased()).jpg")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return (try? jpeg.data.write(to: url)) == nil ? nil : url
        }
        return await bounded(take) ?? nil
    }

    /// The task's value, or nil after `most` seconds (the task is cancelled then).
    private static func bounded<Value: Sendable>(_ task: Task<Value?, Never>) async -> Value? {
        await withTaskGroup(of: Value?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(most * 1_000_000_000))
                task.cancel()
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
