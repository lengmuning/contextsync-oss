import Foundation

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
}
