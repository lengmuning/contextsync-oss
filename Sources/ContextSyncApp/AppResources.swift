import AppKit

enum AppResources {
    static func url(forResource name: String, withExtension ext: String) -> URL? {
        if let direct = Bundle.main.url(forResource: name, withExtension: ext) {
            return direct
        }
        if let resourceURL = Bundle.main.resourceURL {
            let nested = resourceURL.appendingPathComponent("ContextSyncOSS_ContextSyncApp.bundle")
            if let bundle = Bundle(url: nested),
               let url = bundle.url(forResource: name, withExtension: ext) {
                return url
            }
        }
        if Bundle.main.bundleURL.pathExtension != "app" {
            return Bundle.module.url(forResource: name, withExtension: ext)
        }
        return nil
    }

    @MainActor
    static func appLogoImage(size: CGFloat = 128) -> NSImage? {
        let image: NSImage?
        if let svgURL = url(forResource: "ContextSyncLogo", withExtension: "svg"),
           let loaded = NSImage(contentsOf: svgURL) {
            image = loaded
        } else if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
                  let loaded = NSImage(contentsOf: icnsURL) {
            image = loaded
        } else {
            image = nil
        }
        guard let image else { return nil }
        image.size = NSSize(width: size, height: size)
        image.isTemplate = false
        return image
    }
}
