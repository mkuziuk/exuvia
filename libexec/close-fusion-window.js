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
        const doc = attribute(window, 'AXDocument')
        if (!doc || !documents.includes(ObjC.unwrap(doc))) continue
        const role = attribute(window, 'AXSubrole')
        if (!role || ObjC.unwrap(role) !== 'AXStandardWindow') continue
        if (match) throw Error('Ambiguous Fusion console')
        match = window
    }
    return match
}

function run(argv) {
    if (argv.length !== 1 || !argv[0].startsWith('/') || !argv[0].endsWith('.vmx'))
        throw Error('Expected an absolute VMX path')
    if (!$.AXIsProcessTrusted()) return 'Skipped Fusion window cleanup without Accessibility access'
    const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier('com.vmware.fusion')
    if (Number(apps.count) !== 1) return
    const app = $.AXUIElementCreateApplication(apps.firstObject.processIdentifier)
    $.AXUIElementSetMessagingTimeout(app, 0.5)
    const windows = attribute(app, 'AXWindows')
    if (!windows) return 'Could not inspect Fusion windows'
    const window = consoleWindow(windows, argv[0])
    if (!window) return
    const close = attribute(window, 'AXCloseButton')
    if (!close || $.AXUIElementPerformAction(close, $('AXPress')) !== 0)
        throw Error('Could not close the stopped Fusion console')
    return 'Requested closure of the stopped Fusion console'
}
