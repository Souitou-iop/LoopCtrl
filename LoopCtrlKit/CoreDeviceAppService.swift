import Foundation
import IDevice
import os

/// Launch/activate apps through CoreDevice's `appservice`.
enum CoreDeviceAppService {
    private static let log = Logger(subsystem: "top.ebato.loopctrl", category: "coredevice-appservice")

    struct AppInfo {
        let bundleID: String
        let name: String
        let version: String?
        let path: String
        let isSystem: Bool
    }

    struct ProcessInfo {
        let pid: UInt32
        let executableURL: String
    }

    static func launch(bundleID: String, killExisting: Bool) -> Bool {
        CoreDeviceInput.shared.withRSD { adapter, handshake in
            var handle: OpaquePointer?
            if let error = app_service_connect_rsd(adapter, handshake, &handle) {
                log.info("appservice connect failed: \(message(error), privacy: .public)")
                return false
            }
            defer { if let handle { app_service_free(handle) } }
            var response: UnsafeMutablePointer<LaunchResponseC>?
            let error = bundleID.withCString {
                app_service_launch_app(handle, $0, nil, 0, killExisting ? 1 : 0, 0, nil, &response)
            }
            if let error {
                log.info("appservice launch failed: \(message(error), privacy: .public)")
                return false
            }
            if let response { app_service_free_launch_response(response) }
            return true
        } ?? false
    }

    static func listApps(includeSystem: Bool) -> [AppInfo]? {
        CoreDeviceInput.shared.withRSD { adapter, handshake in
            var handle: OpaquePointer?
            if let error = app_service_connect_rsd(adapter, handshake, &handle) {
                log.info("appservice connect failed: \(message(error), privacy: .public)")
                return nil
            }
            defer { if let handle { app_service_free(handle) } }
            var apps: UnsafeMutablePointer<AppListEntryC>?
            var count: UInt = 0
            let error = app_service_list_apps(
                handle,
                0, // app clips
                1, // removable apps
                0, // hidden apps
                0, // internal apps
                includeSystem ? 1 : 0,
                &apps,
                &count
            )
            if let error {
                log.info("appservice list failed: \(message(error), privacy: .public)")
                return nil
            }
            guard let apps else { return [] }
            defer { app_service_free_app_list(apps, count) }
            return (0..<Int(count)).compactMap { index in
                let entry = apps[index]
                guard let bundleID = entry.bundle_identifier.map({ String(cString: $0) }),
                      !bundleID.isEmpty else { return nil }
                let name = entry.name.map { String(cString: $0) } ?? bundleID
                let version = entry.version.map { String(cString: $0) }
                let path = entry.path.map { String(cString: $0) } ?? ""
                return AppInfo(
                    bundleID: bundleID,
                    name: name,
                    version: version,
                    path: path,
                    isSystem: entry.is_first_party != 0
                )
            }
        } ?? nil
    }

    static func listProcesses() -> [ProcessInfo]? {
        CoreDeviceInput.shared.withRSD { adapter, handshake in
            var handle: OpaquePointer?
            if let error = app_service_connect_rsd(adapter, handshake, &handle) {
                log.info("appservice connect failed: \(message(error), privacy: .public)")
                return nil
            }
            defer { if let handle { app_service_free(handle) } }
            var processes: UnsafeMutablePointer<ProcessTokenC>?
            var count: UInt = 0
            let error = app_service_list_processes(handle, &processes, &count)
            if let error {
                log.info("appservice process list failed: \(message(error), privacy: .public)")
                return nil
            }
            guard let processes else { return [] }
            defer { app_service_free_process_list(processes, count) }
            return (0..<Int(count)).compactMap { index in
                let entry = processes[index]
                guard entry.pid > 0 else { return nil }
                let url = entry.executable_url.map { String(cString: $0) } ?? ""
                return ProcessInfo(pid: entry.pid, executableURL: url)
            }
        } ?? nil
    }

    static func processID(forBundleID bundleID: String) -> UInt32? {
        guard let apps = listApps(includeSystem: true),
              let app = apps.first(where: { $0.bundleID == bundleID }),
              !app.path.isEmpty else { return nil }
        let appPath = filePath(app.path)
        guard let processes = listProcesses() else { return nil }
        return processes.first { process in
            let executable = filePath(process.executableURL)
            return executable == appPath || executable.hasPrefix(appPath + "/")
        }?.pid
    }

    static func bundleID(forPID pid: UInt32) -> String? {
        guard let processes = listProcesses(),
              let process = processes.first(where: { $0.pid == pid }),
              let apps = listApps(includeSystem: true) else { return nil }
        let executable = filePath(process.executableURL)
        return apps.first { app in
            guard !app.path.isEmpty else { return false }
            let appPath = filePath(app.path)
            return executable == appPath || executable.hasPrefix(appPath + "/")
        }?.bundleID
    }

    static func filePath(_ value: String) -> String {
        let path: String
        if let url = URL(string: value), url.isFileURL {
            path = url.standardizedFileURL.resolvingSymlinksInPath().path
        } else {
            path = URL(fileURLWithPath: value).standardizedFileURL.resolvingSymlinksInPath().path
        }
        // The app list reports `/var/...` while process executable URLs use
        // `/private/var/...`; both name the same file on iOS.
        return path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }

    static func signal(pid: UInt32, signal: UInt32 = 9) -> Bool {
        CoreDeviceInput.shared.withRSD { adapter, handshake in
            var handle: OpaquePointer?
            if let error = app_service_connect_rsd(adapter, handshake, &handle) {
                log.info("appservice connect failed: \(message(error), privacy: .public)")
                return false
            }
            defer { if let handle { app_service_free(handle) } }
            var response: UnsafeMutablePointer<SignalResponseC>?
            let error = app_service_send_signal(handle, pid, signal, &response)
            if let response { app_service_free_signal_response(response) }
            if let error {
                log.info("appservice signal failed: \(message(error), privacy: .public)")
                return false
            }
            return true
        } ?? false
    }

    private static func message(_ error: UnsafeMutablePointer<IdeviceFfiError>) -> String {
        let text = error.pointee.message.map { String(cString: $0) } ?? "code \(error.pointee.code)"
        idevice_error_free(error)
        return text
    }
}
