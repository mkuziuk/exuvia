// Run with osascript -l JavaScript after the VM has been proved stopped.
ObjC.import('Cocoa')
ObjC.import('ApplicationServices')
// Use Objective-C objects for AX references and the attribute's out parameter.
ObjC.bindFunction('AXUIElementCreateApplication', ['id', ['int']])
ObjC.bindFunction('AXUIElementCopyAttributeValue', ['int', ['id', 'id', 'id*']])
ObjC.bindFunction('AXUIElementPerformAction', ['int', ['id', 'id']])
ObjC.bindFunction('AXUIElementSetMessagingTimeout', ['int', ['id', 'float']])

function attribute(element, name) {
    const value = Ref()
    return $.AXUIElementCopyAttributeValue(element, $(name), value) === 0 ? value[0] : null
}

function consoleWindow(windows, vmx) {
    // Fusion reports the bundle URL for a packaged VM. Staging and live
    // templates have identical titles, so a title is never a fallback.
    const url = ObjC.unwrap($.NSURL.fileURLWithPathIsDirectory(vmx, false).absoluteString)
    const parent = url.slice(0, url.lastIndexOf('/'))
    const documents = [url]
    if (parent.endsWith('.vmwarevm')) documents.push(parent, parent + '/')
    let match = null
    for (let i = 0; i < windows.count; ++i) {
        const window = windows.objectAtIndex(i)
        const role = attribute(window, 'AXSubrole')
        if (!role || ObjC.unwrap(role) !== 'AXStandardWindow') continue
        let doc = attribute(window, 'AXDocument')
        // Only a Fusion VM console can supply a missing document via AXURL.
        // Never override a different document or fall back to the title.
        if (!doc && ObjC.unwrap(attribute(window, 'AXIdentifier')) === 'PLFSMWindow')
            doc = attribute(window, 'AXURL')
        if (!doc) continue
        const path = ObjC.unwrap(doc.isKindOfClass($.NSURL) ? doc.absoluteString : doc)
        if (!documents.includes(path)) continue
        if (match) throw Error('Ambiguous Fusion console')
        match = window
    }
    return match
}

function pressClose(window) {
    const close = attribute(window, 'AXCloseButton')
    if (!close || $.AXUIElementPerformAction(close, $('AXPress')) !== 0)
        throw Error('Could not close the stopped Fusion console')
}

function closeConsole(app, vmx) {
    function windows() {
        const list = attribute(app, 'AXWindows')
        if (!list) throw Error('Could not inspect Fusion windows')
        return list
    }
    let target = consoleWindow(windows(), vmx)
    // Template creation opens a bundle in Fusion. At shutdown the console
    // can briefly lose its URL. Ordinary full clones have no such delay.
    for (let attempt = 0; !target && vmx.includes('.vmwarevm/') && attempt < 3; ++attempt) {
        $.NSThread.sleepForTimeInterval(0.1)
        target = consoleWindow(windows(), vmx)
    }
    if (!target) return 'No matching Fusion console'
    pressClose(target)
    // AXPress returns before Fusion removes the window. Its document can
    // disappear first. Check both the original element and the VM URL.
    for (let attempt = 0; attempt < 10; ++attempt) {
        if (attempt) $.NSThread.sleepForTimeInterval(0.1)
        const current = windows()
        if (!current.containsObject(target) && !consoleWindow(current, vmx))
            return 'Closed Fusion console'
    }
    throw Error('Fusion console still open')
}

function run(argv) {
    if (argv.length !== 1 || !argv[0].startsWith('/') || !argv[0].endsWith('.vmx'))
        throw Error('Expected an absolute VMX path')
    if (!$.AXIsProcessTrusted()) throw Error('Fusion window cleanup needs Accessibility access')
    const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier('com.vmware.fusion')
    if (Number(apps.count) !== 1) throw Error('Could not identify one Fusion application')
    const app = $.AXUIElementCreateApplication(apps.firstObject.processIdentifier)
    $.AXUIElementSetMessagingTimeout(app, 0.5)
    return closeConsole(app, argv[0])
}
