import AppKit
import Security

final class AutoUpdater {
    static let shared = AutoUpdater()

    struct ReleaseInfo {
        let version: String
        let htmlURL: URL
        let assetURL: URL?
        let assetName: String?
    }

    private let repo = "banyudu/parrot"
    private var hasCheckedOnLaunch = false
    private var isUpdating = false

    /// Called before replacing the running app bundle to verify no dictation or clipboard lend is active.
    var isGoodMomentToRestart: () -> Bool = { true }

    private var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    func checkOnLaunch() {
        guard !hasCheckedOnLaunch else { return }
        hasCheckedOnLaunch = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.checkForUpdates(silent: true)
        }
    }

    func checkForUpdates(silent: Bool = false) {
        let urlString = "https://api.github.com/repos/\(repo)/releases/latest"
        guard let url = URL(string: urlString) else { return }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

            guard let data, error == nil, statusCode == 200 else {
                if !silent {
                    DispatchQueue.main.async {
                        if statusCode == 404 {
                            self.showUpToDateAlert()
                        } else {
                            self.showError()
                        }
                    }
                }
                return
            }
            self.handleResponse(data, silent: silent)
        }.resume()
    }

    private func handleResponse(_ data: Data, silent: Bool) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tagName = json["tag_name"] as? String,
              let htmlURLString = json["html_url"] as? String,
              let htmlURL = URL(string: htmlURLString) else {
            if !silent {
                DispatchQueue.main.async { self.showError() }
            }
            return
        }

        let latestVersion = tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName
        let assets = (json["assets"] as? [[String: Any]]) ?? []
        let preferredAsset = assets.first(where: {
            guard let name = ($0["name"] as? String)?.lowercased() else { return false }
            return name.hasSuffix(".zip") || name.hasSuffix(".dmg")
        })
        let assetURL = (preferredAsset?["browser_download_url"] as? String).flatMap(URL.init(string:))
        let assetName = preferredAsset?["name"] as? String
        let release = ReleaseInfo(version: latestVersion, htmlURL: htmlURL, assetURL: assetURL, assetName: assetName)

        DispatchQueue.main.async {
            if self.isNewer(latestVersion, than: self.currentVersion) {
                self.showUpdateAlert(release)
            } else if !silent {
                self.showUpToDateAlert()
            }
        }
    }

    private func isNewer(_ remote: String, than local: String) -> Bool {
        let r = remote.split(separator: ".").compactMap { Int($0) }
        let l = local.split(separator: ".").compactMap { Int($0) }
        for i in 0..<max(r.count, l.count) {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv > lv { return true }
            if rv < lv { return false }
        }
        return false
    }

    private func showUpdateAlert(_ release: ReleaseInfo) {
        let appURL = Bundle.main.bundleURL
        let canReplaceInPlace = release.assetURL != nil
            && !appURL.path.contains("/AppTranslocation/")
            && Self.signerRequirement(of: appURL) != nil

        let alert = NSAlert()
        alert.messageText = "Parrot \(release.version) Available"
        if canReplaceInPlace {
            alert.informativeText = "A new version of Parrot is available (current: \(currentVersion)). Update in place to preserve Accessibility permissions."
        } else {
            alert.informativeText = "A new version of Parrot is available. You are currently running \(currentVersion)."
        }
        alert.alertStyle = .informational
        alert.addButton(withTitle: canReplaceInPlace ? "Update & Relaunch" : "Download")
        alert.addButton(withTitle: "Later")

        if alert.runModal() == .alertFirstButtonReturn {
            if canReplaceInPlace, let assetURL = release.assetURL, let assetName = release.assetName {
                installInPlace(release: release, assetURL: assetURL, assetName: assetName)
            } else {
                NSWorkspace.shared.open(release.htmlURL)
            }
        }
    }

    private func installInPlace(release: ReleaseInfo, assetURL: URL, assetName: String) {
        guard !isUpdating else { return }
        let appURL = Bundle.main.bundleURL
        guard let signer = Self.signerRequirement(of: appURL) else {
            NSWorkspace.shared.open(release.htmlURL)
            return
        }
        isUpdating = true

        Task.detached { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            let tempDir = fm.temporaryDirectory.appendingPathComponent("parrot-update-\(UUID().uuidString)")
            defer {
                try? fm.removeItem(at: tempDir)
                DispatchQueue.main.async { self.isUpdating = false }
            }

            do {
                try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let downloadFile = tempDir.appendingPathComponent(assetName)
                let (tempDownload, response) = try await URLSession.shared.download(from: assetURL)
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard statusCode == 200 else {
                    throw Self.updateError("Download failed with HTTP \(statusCode).")
                }
                try fm.moveItem(at: tempDownload, to: downloadFile)

                let replacementDir = try fm.url(
                    for: .itemReplacementDirectory,
                    in: .userDomainMask,
                    appropriateFor: appURL,
                    create: true
                )
                defer { try? fm.removeItem(at: replacementDir) }

                let extractedApp = try Self.extractApp(from: downloadFile, into: replacementDir)
                guard Self.isSigned(extractedApp, matching: signer) else {
                    throw Self.updateError("Code signature verification failed; update aborted.")
                }
                guard Self.bundleInfo(extractedApp, key: "CFBundleShortVersionString") == release.version else {
                    throw Self.updateError("Downloaded bundle version does not match \(release.version).")
                }
                if let minOS = Self.bundleInfo(extractedApp, key: "LSMinimumSystemVersion"),
                   !Self.isOSSupported(minOS) {
                    throw Self.updateError("Parrot \(release.version) requires macOS \(minOS) or later.")
                }

                while await !MainActor.run(body: { self.isGoodMomentToRestart() }) {
                    try await Task.sleep(nanoseconds: 200_000_000)
                }

                _ = try fm.replaceItemAt(appURL, withItemAt: extractedApp, options: .usingNewMetadataOnly)
                try Self.relaunch(appURL, afterPID: ProcessInfo.processInfo.processIdentifier)
                DispatchQueue.main.async {
                    UserDefaults.standard.synchronize()
                    _exit(0)
                }
            } catch {
                NSLog("[Updater] In-place update failed: %@", error.localizedDescription)
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "Update Failed"
                    alert.informativeText = "\(error.localizedDescription)\n\nYou can still download the release manually."
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "Open Release Page")
                    alert.addButton(withTitle: "Cancel")
                    if alert.runModal() == .alertFirstButtonReturn {
                        NSWorkspace.shared.open(release.htmlURL)
                    }
                }
            }
        }
    }

    private static func extractApp(from archive: URL, into destination: URL) throws -> URL {
        let lower = archive.lastPathComponent.lowercased()
        let fm = FileManager.default
        let targetApp = destination.appendingPathComponent("Parrot.app")

        if lower.hasSuffix(".zip") {
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-x", "-k", archive.path, destination.path]
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else {
                throw updateError("Failed to unpack ZIP archive.")
            }
        } else if lower.hasSuffix(".dmg") {
            let mountPoint = destination.appendingPathComponent("mnt")
            try fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            let attach = Process()
            attach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            attach.arguments = ["attach", "-nobrowse", "-readonly", "-mountpoint", mountPoint.path, archive.path]
            attach.standardOutput = Pipe()
            attach.standardError = Pipe()
            try attach.run()
            attach.waitUntilExit()
            guard attach.terminationStatus == 0 else {
                throw updateError("Failed to mount DMG image.")
            }
            defer {
                let detach = Process()
                detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                detach.arguments = ["detach", "-quiet", mountPoint.path]
                try? detach.run()
                detach.waitUntilExit()
            }
            let mountedApp = mountPoint.appendingPathComponent("Parrot.app")
            guard fm.fileExists(atPath: mountedApp.path) else {
                throw updateError("Parrot.app not found inside DMG.")
            }
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = [mountedApp.path, targetApp.path]
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else {
                throw updateError("Failed to copy Parrot.app from DMG.")
            }
        } else {
            throw updateError("Unsupported archive format.")
        }

        guard let attrs = try? fm.attributesOfItem(atPath: targetApp.path),
              attrs[.type] as? FileAttributeType == .typeDirectory else {
            throw updateError("Extracted Parrot.app is not a valid bundle directory.")
        }
        return targetApp
    }

    private static func relaunch(_ appURL: URL, afterPID pid: pid_t) throws {
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = [
            "-c",
            #"while kill -0 "$1" 2>/dev/null; do sleep 0.1; done; for i in 1 2 3 4 5; do /usr/bin/open "$2" && exit; sleep 1; done"#,
            "sh",
            "\(pid)",
            appURL.path,
        ]
        try sh.run()
    }

    private static func signerRequirement(of appURL: URL) -> SecRequirement? {
        var code: SecStaticCode?
        var info: CFDictionary?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &code) == errSecSuccess,
              let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let certs = (info as? [CFString: Any])?[kSecCodeInfoCertificates] as? [SecCertificate],
              !certs.isEmpty,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess
        else {
            return nil
        }
        return requirement
    }

    private static func isSigned(_ appURL: URL, matching requirement: SecRequirement) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &code) == errSecSuccess, let code else {
            return false
        }
        let flags = kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags), requirement) == errSecSuccess
    }

    private static func bundleInfo(_ appURL: URL, key: String) -> String? {
        NSDictionary(contentsOf: appURL.appendingPathComponent("Contents/Info.plist"))?[key] as? String
    }

    private static func isOSSupported(_ versionString: String) -> Bool {
        let parts = versionString.split(separator: ".").compactMap { Int($0) } + [0, 0, 0]
        let required = OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts[1], patchVersion: parts[2])
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(required)
    }

    private static func updateError(_ message: String) -> NSError {
        NSError(domain: "AutoUpdater", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func showUpToDateAlert() {
        let alert = NSAlert()
        alert.messageText = "You're Up to Date"
        alert.informativeText = "Parrot \(currentVersion) is the latest version."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func showError() {
        let alert = NSAlert()
        alert.messageText = "Update Check Failed"
        alert.informativeText = "Could not check for updates. Please check your internet connection."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
