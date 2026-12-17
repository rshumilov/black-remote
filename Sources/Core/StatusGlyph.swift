import AppKit

// AppKit tints the menu bar icons as templates. White also uses its symbol
// in the connection command, including the selected state.
enum StatusGlyph {
  static let whiteSymbol = "pointer.arrow.ipad.and.square.on.square.dashed"
  static func install(on item: NSStatusItem, host: Bool) {
    let name = host ? "Black Remote Host" : "Black Remote"
    let icon = download()
    icon?.isTemplate = true
    icon?.accessibilityDescription = name
    item.button?.setAccessibilityLabel(name)
    item.button?.imagePosition = .imageOnly
    item.button?.image = icon
  }
  static func download() -> NSImage? {
    NSImage(systemSymbolName: whiteSymbol, accessibilityDescription: "Black Remote")?
      .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
  }
}
