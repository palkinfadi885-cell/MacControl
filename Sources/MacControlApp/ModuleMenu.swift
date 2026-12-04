import AppKit
import MacControlCore

@MainActor
protocol MenuModule: MacControlModule {
    func populate(_ menu: NSMenu)
}

@MainActor
func menuLabel(_ title: String) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.isEnabled = false
    return item
}

@MainActor
func menuAction(_ title: String, target: AnyObject, action: Selector,
                enabled: Bool = true, on: Bool = false) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
    item.target = target
    item.isEnabled = enabled
    item.state = on ? .on : .off
    return item
}

@MainActor
func controlRow(_ title: String, control: NSControl) -> NSMenuItem {
    let row = NSMenuItem()
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 30))
    let label = NSTextField(labelWithString: title)
    label.frame = NSRect(x: 14, y: 7, width: 75, height: 18)
    control.frame = NSRect(x: 92, y: 4, width: 130, height: 23)
    control.setAccessibilityLabel(title)
    view.addSubview(label)
    view.addSubview(control)
    row.view = view
    return row
}
