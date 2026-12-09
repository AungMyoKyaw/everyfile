import AppKit
import Quartz

@MainActor
final class QuickLookPaneController: NSViewController {
    private let previewView = QLPreviewView(frame: .zero, style: .normal)!

    override func loadView() {
        let container = NSView()
        container.wantsLayer = true
        previewView.translatesAutoresizingMaskIntoConstraints = false
        previewView.autostarts = true
        container.addSubview(previewView)
        NSLayoutConstraint.activate([
            previewView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            previewView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            previewView.topAnchor.constraint(equalTo: container.topAnchor),
            previewView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        self.view = container
    }

    func updatePreview(url: URL?) {
        if let url, FileManager.default.fileExists(atPath: url.path) {
            previewView.previewItem = url as NSURL
        } else {
            previewView.previewItem = nil
        }
    }
}
