//
//  NomadFs.swift
//  Swift wrapper over the NomadFS C ABI.
//
//  A `NomadFs` value owns one node handle (config, storage, identity,
//  trust store). Calls are thread-safe, and folder downloads can be
//  canceled from another thread.
//
import CNomadFs
import Foundation

public final class NomadFs {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var activeFolders: [OpaquePointer] = []
    private var closingHandle: OpaquePointer?

    /// Opens a node from a `nomadfs.conf` path; returns nil on a bad or
    /// missing config.
    public static func open(configPath: String) -> NomadFs? {
        guard let handle = configPath.withCString(nomadfs_node_new) else {
            return nil
        }
        return NomadFs(handle: handle)
    }

    private init(handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        close()
    }

    /// Binds the TCP listener; connections are accepted in the background.
    /// After stop, create a new node to restart.
    @discardableResult
    public func run() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return nomadfs_node_run(handle)
    }

    /// Signals the listener to stop and joins its thread.
    @discardableResult
    public func stop() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return nomadfs_node_stop(handle)
    }

    /// Connects to comma-separated `tcp://host:port` bootstrap peers.
    @discardableResult
    public func bootstrap(urlsCsv: String) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return urlsCsv.withCString { nomadfs_node_bootstrap(handle, $0) }
    }

    /// Stores the file; returns its root CID (64 hex characters) or nil
    /// while offline (blocks stay local; retry announces).
    public func put(inPath: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return inPath.withCString { path -> String? in
            guard let cid = nomadfs_put_file(handle, path) else { return nil }
            defer { nomadfs_free(cid) }
            return String(cString: cid)
        }
    }

    /// Reassembles the file rooted at `cid` into `outPath`.
    @discardableResult
    public func get(cid: String, outPath: String) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return cid.withCString { cidPtr in
            outPath.withCString { outPtr in
                nomadfs_get_file(handle, cidPtr, outPtr)
            }
        }
    }

    public enum Status {
        public static let ok: Int32 = NOMADFS_OK
        public static let invalidArgument: Int32 = NOMADFS_INVALID_ARGUMENT
        public static let storageDisabled: Int32 = NOMADFS_STORAGE_DISABLED
        public static let unavailable: Int32 = NOMADFS_UNAVAILABLE
        public static let fileTooLarge: Int32 = NOMADFS_FILE_TOO_LARGE
        public static let notFound: Int32 = NOMADFS_NOT_FOUND
        public static let canceled: Int32 = NOMADFS_CANCELED
        public static let alreadyExists: Int32 = NOMADFS_ALREADY_EXISTS
        public static let folderTooLarge: Int32 = NOMADFS_FOLDER_TOO_LARGE
        public static let internalError: Int32 = NOMADFS_INTERNAL_ERROR
        public static let noSpace: Int32 = NOMADFS_NO_SPACE
        public static let permissionDenied: Int32 = NOMADFS_PERMISSION_DENIED
        public static let invalidData: Int32 = NOMADFS_INVALID_DATA
        /// If summary allocation failed, the copied folder stays in place.
        public static let outOfMemory: Int32 = NOMADFS_OUT_OF_MEMORY
    }

    /// Use one token per copy for independent cancellation.
    public final class CancelToken: Sendable {
        // The pointer is immutable, and the C flag is atomic.
        fileprivate nonisolated(unsafe) let pointer: OpaquePointer

        public init() throws {
            guard let pointer = nomadfs_cancel_new() else {
                throw FolderError(status: Status.outOfMemory, summaryJSON: nil)
            }
            self.pointer = pointer
        }

        /// Cancels this copy, including before it starts.
        public func cancel() {
            nomadfs_cancel_set(pointer)
        }

        deinit {
            nomadfs_cancel_free(pointer)
        }
    }

    public typealias FolderProgress = (_ filesDone: UInt32, _ filesTotal: UInt32, _ bytesDone: UInt64, _ bytesTotal: UInt64) -> Void

    public struct FolderError: Error {
        public let status: Int32
        public let summaryJSON: String?
    }

    /// Downloads a swarm folder (empty for root) and returns the JSON summary.
    /// Blocks for the whole copy. Call off the UI thread.
    /// Progress runs synchronously on the calling thread.
    public func getSwarmFolder(dir: String, outDir: String, cancel: CancelToken? = nil, progress: FolderProgress? = nil) throws -> String {
        try getFolder(source: dir, peer: nil, outDir: outDir, cancel: cancel, progress: progress)
    }

    /// Downloads a shared directory and returns the JSON summary.
    /// Blocks for the whole copy. Call off the UI thread.
    /// Progress runs synchronously on the calling thread.
    public func getShareFolder(peerHex: String, dirCidHex: String, outDir: String, cancel: CancelToken? = nil, progress: FolderProgress? = nil) throws -> String {
        try getFolder(source: dirCidHex, peer: peerHex, outDir: outDir, cancel: cancel, progress: progress)
    }

    /// Requests cancellation of all active folder downloads.
    @discardableResult
    public func cancelFolders() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return nomadfs_cancel_folders(handle)
    }

    private func getFolder(source: String, peer: String?, outDir: String, cancel: CancelToken?, progress: FolderProgress?) throws -> String {
        guard !source.utf8.contains(0), peer?.utf8.contains(0) != true, !outDir.utf8.contains(0) else {
            throw FolderError(status: Status.invalidArgument, summaryJSON: nil)
        }
        let token = try cancel ?? CancelToken()
        lock.lock()
        guard let handle = handle else {
            lock.unlock()
            throw FolderError(status: Status.invalidArgument, summaryJSON: nil)
        }
        activeFolders.append(token.pointer)
        lock.unlock()
        defer {
            lock.lock()
            activeFolders.remove(at: activeFolders.firstIndex(of: token.pointer)!)
            if activeFolders.isEmpty, let closingHandle = closingHandle {
                nomadfs_node_free(closingHandle)
                self.closingHandle = nil
            }
            lock.unlock()
        }

        var summary: UnsafeMutablePointer<CChar>?
        var storedProgress = progress
        let callback: nomadfs_folder_progress_fn? = progress == nil ? nil : Self.reportFolderProgress
        let status = withUnsafeMutablePointer(to: &storedProgress) { context in
            source.withCString { sourcePtr in
                outDir.withCString { outPtr in
                    if let peer = peer {
                        return peer.withCString {
                            nomadfs_get_share_folder(handle, $0, sourcePtr, outPtr, token.pointer, callback, context, &summary)
                        }
                    }
                    return nomadfs_get_swarm_folder(handle, sourcePtr, outPtr, token.pointer, callback, context, &summary)
                }
            }
        }
        defer { nomadfs_free(summary) }
        let json = summary.map { String(cString: $0) }
        guard status == Status.ok else {
            throw FolderError(status: status, summaryJSON: json)
        }
        guard let json else {
            throw FolderError(status: Status.internalError, summaryJSON: nil)
        }
        return json
    }

    private static let reportFolderProgress: nomadfs_folder_progress_fn = { ctx, filesDone, filesTotal, bytesDone, bytesTotal in
        ctx?.assumingMemoryBound(to: Optional<FolderProgress>.self).pointee?(filesDone, filesTotal, bytesDone, bytesTotal)
    }

    /// This node's device ID as 64 hex characters, or nil on failure.
    public func deviceId() -> String? {
        lock.lock()
        defer { lock.unlock() }
        var buffer = [UInt8](repeating: 0, count: 65)
        // The C call writes 64 hex bytes; the length-1 room covers the NUL.
        guard nomadfs_node_device_id(handle, &buffer, buffer.count) == 0 else { return nil }
        return String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
    }

    /// Cancels folder downloads and frees the handle after they return.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let handle = handle {
            if activeFolders.isEmpty {
                nomadfs_node_free(handle)
            } else {
                // Includes calls that have yet to enter the C ABI.
                for token in activeFolders { nomadfs_cancel_set(token) }
                closingHandle = handle
            }
            self.handle = nil
        }
    }
}
