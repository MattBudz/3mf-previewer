import AppKit

// macOS only loads Quick Look extensions that are inside an app. This app exists to contain them.
let app = NSApplication.shared
app.setActivationPolicy(.regular)
app.activate(ignoringOtherApps: true)

let alert = NSAlert()
alert.messageText = "3MF Previewer is installed"
alert.informativeText = """
Select a 3MF file in Finder and press Space to see the model. Drag to rotate it.

You do not need to keep this app open. If you see no preview, open System Settings, \
go to General > Login Items & Extensions > Quick Look, and turn on 3MF Previewer.
"""
alert.runModal()
