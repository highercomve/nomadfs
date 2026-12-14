package net.nomadfs;

import java.nio.ByteBuffer;
import java.nio.CharBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;

/**
 * JNI binding over the NomadFS C ABI (libnomadfs.so via libnomadfs_jni.so).
 *
 * One instance wraps one node handle. Calls are thread-safe, and folder
 * downloads can be canceled from a different thread.
 */
public final class NomadFs implements AutoCloseable {
    static {
        // The C ABI library is produced by Zig; see zig-out/lib.
        System.loadLibrary("nomadfs");
        System.loadLibrary("nomadfs_jni");
    }

    private long handle;
    private final ArrayList<Long> activeFolders = new ArrayList<>();
    private long closingHandle;

    private NomadFs(long handle) {
        this.handle = handle;
    }

    /** Returns a node for the given conf file, or null on a bad config. */
    public static NomadFs open(String configPath) {
        long handle = newNode(configPath);
        return handle == 0 ? null : new NomadFs(handle);
    }

    public synchronized int run() {
        return run(handle);
    }

    public synchronized int stop() {
        return stop(handle);
    }

    /**
     * Connects to comma-separated tcp://host:port bootstrap peers in the
     * background.
     */
    public synchronized int bootstrap(String urlsCsv) {
        return bootstrap(handle, urlsCsv);
    }

    /**
     * Stores the file and returns its root CID (64 hex characters), or
     * null while the provider record cannot reach its write quorum.
     * Blocks are kept locally either way; a retry announces them.
     */
    public synchronized String put(String inPath) {
        return put(handle, inPath);
    }

    /** Reassembles the file rooted at `cid` into `outPath`. */
    public synchronized int get(String cid, String outPath) {
        return get(handle, cid, outPath);
    }

    public static final int OK = 0;
    public static final int INVALID_ARGUMENT = 1;
    public static final int STORAGE_DISABLED = 2;
    public static final int UNAVAILABLE = 3;
    public static final int FILE_TOO_LARGE = 4;
    public static final int NOT_FOUND = 5;
    public static final int CANCELED = 6;
    public static final int ALREADY_EXISTS = 7;
    public static final int FOLDER_TOO_LARGE = 8;
    public static final int INTERNAL_ERROR = 9;
    public static final int NO_SPACE = 10;
    public static final int PERMISSION_DENIED = 11;
    public static final int INVALID_DATA = 12;
    /** If summary allocation failed, the copied folder stays in place. */
    public static final int OUT_OF_MEMORY = 13;

    /** A callback exception cancels the copy and propagates to the caller. */
    @FunctionalInterface
    public interface FolderProgress {
        void onProgress(int filesDone, int filesTotal, long bytesDone, long bytesTotal);
    }

    /** Use one token per copy for independent cancellation. */
    public static final class CancelToken implements AutoCloseable {
        private long token = newCancel();
        private boolean closed;
        private int users;

        public CancelToken() throws FolderException {
            if (token == 0) throw new FolderException(OUT_OF_MEMORY, null);
        }

        /** Cancels this copy, including before it starts. */
        public synchronized void cancel() {
            if (token != 0) setCancel(token);
        }

        /** Cancels and releases the token after any active calls return. */
        @Override
        public synchronized void close() {
            if (closed) return;
            closed = true;
            cancel();
            if (users == 0) freeToken();
        }

        private synchronized long acquire() throws FolderException {
            if (closed) throw new FolderException(INVALID_ARGUMENT, null);
            users++;
            return token;
        }

        private synchronized void release() {
            if (--users == 0 && closed) freeToken();
        }

        private void freeToken() {
            freeCancel(token);
            token = 0;
        }
    }

    public static final class FolderException extends Exception {
        private static final long serialVersionUID = 1L;

        public final int status;
        public final String summaryJson;

        private FolderException(int status, String summaryJson) {
            super("Folder download failed with status " + status);
            this.status = status;
            this.summaryJson = summaryJson;
        }
    }

    /** Downloads a swarm folder (empty for root). Call off the UI thread. */
    public String getSwarmFolder(String dir, String outDir) throws FolderException {
        return getSwarmFolder(dir, outDir, null, null);
    }

    /** Blocks for the whole swarm folder copy. Call off the UI thread.
     * Progress runs on the calling thread. */
    public String getSwarmFolder(String dir, String outDir, CancelToken cancel, FolderProgress progress)
            throws FolderException {
        return getFolder(cString(dir), null, cString(outDir), cancel, progress);
    }

    /** Downloads a shared directory. Call off the UI thread. */
    public String getShareFolder(String peerHex, String dirCidHex, String outDir) throws FolderException {
        return getShareFolder(peerHex, dirCidHex, outDir, null, null);
    }

    /** Blocks for the whole shared folder copy. Call off the UI thread.
     * Progress runs on the calling thread. */
    public String getShareFolder(String peerHex, String dirCidHex, String outDir, CancelToken cancel,
                                 FolderProgress progress) throws FolderException {
        return getFolder(cString(dirCidHex), cString(peerHex), cString(outDir), cancel, progress);
    }

    /** Requests cancellation of all registered native folder downloads. */
    public synchronized int cancelFolders() {
        return cancelFolders(handle);
    }

    private static byte[] cString(String value) throws FolderException {
        if (value == null || value.indexOf('\0') >= 0) throw new FolderException(INVALID_ARGUMENT, null);
        try {
            ByteBuffer utf8 = StandardCharsets.UTF_8.newEncoder().encode(CharBuffer.wrap(value));
            byte[] result = new byte[utf8.remaining() + 1];
            utf8.get(result, 0, result.length - 1);
            return result;
        } catch (CharacterCodingException e) {
            throw new FolderException(INVALID_ARGUMENT, null);
        }
    }

    private String getFolder(byte[] source, byte[] peer, byte[] outDir, CancelToken cancel,
                             FolderProgress progress) throws FolderException {
        CancelToken effective = cancel == null ? new CancelToken() : cancel;
        final long token = effective.acquire();
        try {
            return getFolder(source, peer, outDir, token, progress);
        } finally {
            effective.release();
            if (cancel == null) effective.close();
        }
    }

    private String getFolder(byte[] source, byte[] peer, byte[] outDir, Long token,
                             FolderProgress progress) throws FolderException {
        final long node;
        synchronized (this) {
            node = handle;
            if (node == 0) throw new FolderException(INVALID_ARGUMENT, null);
            activeFolders.add(token);
        }
        try {
            byte[][] summary = new byte[1][];
            int status = downloadFolder(node, source, peer, outDir, token, progress, summary);
            String json = summary[0] == null ? null : new String(summary[0], StandardCharsets.UTF_8);
            if (status != OK) throw new FolderException(status, json);
            return json;
        } finally {
            synchronized (this) {
                activeFolders.remove(token);
                if (activeFolders.isEmpty() && closingHandle != 0) {
                    free(closingHandle);
                    closingHandle = 0;
                }
            }
        }
    }

    /** This node's device ID as 64 hex characters, or null on failure. */
    public synchronized String deviceId() {
        return deviceId(handle);
    }

    /** Cancels folder downloads and frees the handle after they return. */
    @Override
    public synchronized void close() {
        if (handle != 0) {
            if (activeFolders.isEmpty()) {
                free(handle);
            } else {
                // Includes calls that have yet to enter JNI.
                for (int i = 0; i < activeFolders.size(); i++) setCancel(activeFolders.get(i));
                closingHandle = handle;
            }
            handle = 0;
        }
    }

    private static native long newNode(String configPath);
    private static native void free(long handle);
    private static native int run(long handle);
    private static native int stop(long handle);
    private static native int bootstrap(long handle, String urlsCsv);
    private static native String put(long handle, String inPath);
    private static native int get(long handle, String cid, String outPath);
    private static native long newCancel();
    private static native void setCancel(long token);
    private static native void freeCancel(long token);
    private static native int downloadFolder(long handle, byte[] source, byte[] peer, byte[] outDir,
                                             long token, FolderProgress progress, byte[][] summary);
    private static native int cancelFolders(long handle);
    private static native String deviceId(long handle);
}
