#!/bin/zsh
set -euo pipefail

output_dir=${1:-}
if [[ -z "$output_dir" ]]; then
  print -u2 "usage: make-fixture.zsh OUTPUT_DIR"
  exit 64
fi

expected_secret_hash=${EXUVIA_FIXTURE_SECRET_SHA256:-}
hash_pattern='^[0-9a-f]{64}$'
[[ -z "$expected_secret_hash" || "$expected_secret_hash" =~ $hash_pattern ]] || {
  print -u2 "EXUVIA_FIXTURE_SECRET_SHA256 must be empty or 64 lowercase hexadecimal characters"
  exit 64
}

mkdir -p "$output_dir"
app="$output_dir/Exuvia Fixture.app"
zip="$output_dir/Exuvia-Fixture.zip"
dmg_root="$output_dir/dmg-root"
dmg="$output_dir/Exuvia-Fixture.dmg"
source_file="$output_dir/main.swift"

/bin/rm -rf "$app" "$dmg_root"
/bin/rm -f "$zip" "$dmg"

cat > "$source_file" <<'SWIFT'
import AppKit
import CryptoKit

// Require the app to receive a continuous stroke. A tap, a cursor overlay
// or a pair of clicks must never count as a successful drag.
final class DragProbe: NSView {
    weak var status: NSTextField?
    private var stroke: NSBezierPath?
    private var crossed = false
    private var strokes = 0

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        if let stroke {
            NSColor.controlAccentColor.setStroke()
            stroke.stroke()
        } else {
            ("Drag left to right" as NSString).draw(at: NSPoint(x: 12, y: 10),
                withAttributes: [.foregroundColor: NSColor.secondaryLabelColor])
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        crossed = false
        stroke = point.x < bounds.width / 3 ? NSBezierPath() : nil
        stroke?.lineWidth = 4
        stroke?.move(to: point)
        status?.stringValue = "exuvia fixture pressed"
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        stroke?.line(to: point)
        if bounds.contains(point) && point.x >= bounds.width * 2 / 3 { crossed = true }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let end = convert(event.locationInWindow, from: nil)
        let complete = stroke != nil && crossed && bounds.contains(end) && end.x >= bounds.width * 2 / 3
        guard complete else {
            status?.stringValue = "exuvia fixture incomplete"
            return
        }
        strokes += 1
        status?.stringValue = strokes == 1 ? "exuvia fixture dragged" : "exuvia fixture stroke \(strokes)"
    }
}
SWIFT

printf '%s\n' \
  '' \
  'final class AppDelegate: NSObject, NSApplicationDelegate {' \
  '    private var window: NSWindow!' \
  '    private var statusLabel: NSTextField!' \
  '    private var input: NSTextField!' \
  '    private var secretInput: NSSecureTextField!' \
  "    private let expectedSecretHash = \"$expected_secret_hash\"" \
  '' \
  '    func applicationDidFinishLaunching(_ notification: Notification) {' \
  '        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 340),' \
  '                          styleMask: [.titled, .closable, .miniaturizable],' \
  '                          backing: .buffered, defer: false)' \
  '        window.title = "Exuvia Fixture"' \
  '        window.isReleasedWhenClosed = false' \
  '' \
  '        statusLabel = NSTextField(labelWithString: "exuvia fixture ready")' \
  '        statusLabel.frame = NSRect(x: 32, y: 284, width: 456, height: 24)' \
  '        statusLabel.setAccessibilityIdentifier("fixture-status")' \
  '' \
  '        input = NSTextField(frame: NSRect(x: 32, y: 232, width: 456, height: 30))' \
  '        input.placeholderString = "Enter test value"' \
  '        input.setAccessibilityIdentifier("fixture-input")' \
  '' \
  '        let button = NSButton(title: "Change state", target: self, action: #selector(changeState))' \
  '        button.frame = NSRect(x: 368, y: 184, width: 120, height: 32)' \
  '        button.bezelStyle = .rounded' \
  '        button.setAccessibilityIdentifier("fixture-change-state")' \
  '        let probe = DragProbe(frame: NSRect(x: 32, y: 182, width: 290, height: 36))' \
  '        probe.status = statusLabel' \
  '        probe.setAccessibilityElement(true)' \
  '        probe.setAccessibilityRole(.group)' \
  '        probe.setAccessibilityLabel("Drag left to right")' \
  '        probe.setAccessibilityIdentifier("fixture-drag")' \
  '        window.contentView?.addSubview(probe)' \
  '' \
  '        secretInput = NSSecureTextField(frame: NSRect(x: 32, y: 112, width: 456, height: 30))' \
  '        secretInput.placeholderString = "Authorized test credential"' \
  '        secretInput.setAccessibilityIdentifier("fixture-secret")' \
  '' \
  '        let authenticate = NSButton(title: "Authenticate", target: self, action: #selector(authenticate))' \
  '        authenticate.frame = NSRect(x: 368, y: 64, width: 120, height: 32)' \
  '        authenticate.bezelStyle = .rounded' \
  '        authenticate.setAccessibilityIdentifier("fixture-authenticate")' \
  '' \
  '        window.contentView?.addSubview(statusLabel)' \
  '        window.contentView?.addSubview(input)' \
  '        window.contentView?.addSubview(button)' \
  '        window.contentView?.addSubview(secretInput)' \
  '        window.contentView?.addSubview(authenticate)' \
  '        window.initialFirstResponder = input' \
  '        window.center()' \
  '        window.makeKeyAndOrderFront(nil)' \
  '        NSApp.activate(ignoringOtherApps: true)' \
  '    }' \
  '' \
  '    @objc private func changeState() {' \
  '        statusLabel.stringValue = "exuvia fixture changed: \(input.stringValue)"' \
  '    }' \
  '' \
  '    @objc private func authenticate() {' \
  '        let digest = SHA256.hash(data: Data(secretInput.stringValue.utf8))' \
  '            .map { String(format: "%02x", $0) }.joined()' \
  '        secretInput.stringValue = ""' \
  '        if !expectedSecretHash.isEmpty && digest == expectedSecretHash {' \
  '            statusLabel.stringValue = "exuvia secret accepted"' \
  '        } else {' \
  '            statusLabel.stringValue = "exuvia secret rejected"' \
  '        }' \
  '    }' \
  '' \
  '    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }' \
  '}' \
  '' \
  'let app = NSApplication.shared' \
  'let delegate = AppDelegate()' \
  'app.delegate = delegate' \
  'app.setActivationPolicy(.regular)' \
  'app.run()' >> "$source_file"

mkdir -p "$app/Contents/MacOS"
swiftc=$(/usr/bin/xcrun --find swiftc)
sdk=$(/usr/bin/xcrun --show-sdk-path)
# The Tahoe 26.x Command Line Tools SDK currently lacks an arm64 Swift
# standard-library slice on this host. Prefer the installed 15.4 SDK for this
# deliberately macOS 14-compatible fixture until Apple fixes that toolchain.
[[ ! -d /Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk ]] || \
  sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX15.4.sdk
"$swiftc" -sdk "$sdk" -target arm64-apple-macos14.0 "$source_file" -framework AppKit -o "$app/Contents/MacOS/ExuviaFixture"
/usr/bin/plutil -create xml1 "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string com.exuvia.fixture "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleName -string 'Exuvia Fixture' "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleDisplayName -string 'Exuvia Fixture' "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleExecutable -string ExuviaFixture "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundlePackageType -string APPL "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleShortVersionString -string 1.0 "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleVersion -string 1 "$app/Contents/Info.plist"
/usr/bin/plutil -insert LSMinimumSystemVersion -string 14.0 "$app/Contents/Info.plist"
/usr/bin/codesign --force --deep --sign - "$app"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
mkdir -p "$dmg_root"
/usr/bin/ditto "$app" "$dmg_root/Exuvia Fixture.app"
/usr/bin/hdiutil create -quiet -fs HFS+ -srcfolder "$dmg_root" "$dmg"

/usr/bin/shasum -a 256 "$zip" "$dmg"
print -r -- "$app"
print -r -- "$zip"
print -r -- "$dmg"
