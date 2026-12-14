//! JNI bridge for the NomadFS C ABI.
//!
//! Compiled with the Android NDK (see Android.mk) and linked against the
//! zig-built `libnomadfs.so`. Every Java surface in
//! `java/net/nomadfs/NomadFs.java` maps 1:1 to an entry here; lifecycle
//! ownership stays in Java: a handle acquired via newNode is released by
//! exactly one free() call from NomadFs.close().

#include <jni.h>
#include <stdint.h>
#include <string.h>
#include "nomadfs.h"

static NomadNode *asNode(jlong handle) {
    return (NomadNode *)(intptr_t)handle;
}

JNIEXPORT jlong JNICALL
Java_net_nomadfs_NomadFs_newNode(JNIEnv *env, jclass _cls, jstring j_path) {
    (void)_cls;
    const char *path = (*env)->GetStringUTFChars(env, j_path, NULL);
    if (path == NULL) return 0;
    NomadNode *node = nomadfs_node_new(path);
    (*env)->ReleaseStringUTFChars(env, j_path, path);
    return (jlong)(intptr_t)node;
}

JNIEXPORT void JNICALL
Java_net_nomadfs_NomadFs_free(JNIEnv *env, jclass _cls, jlong handle) {
    (void)env;
    (void)_cls;
    nomadfs_node_free(asNode(handle));
}

JNIEXPORT jint JNICALL
Java_net_nomadfs_NomadFs_run(JNIEnv *env, jclass _cls, jlong handle) {
    (void)env;
    (void)_cls;
    return nomadfs_node_run(asNode(handle));
}

JNIEXPORT jint JNICALL
Java_net_nomadfs_NomadFs_stop(JNIEnv *env, jclass _cls, jlong handle) {
    (void)env;
    (void)_cls;
    return nomadfs_node_stop(asNode(handle));
}

JNIEXPORT jint JNICALL
Java_net_nomadfs_NomadFs_bootstrap(JNIEnv *env, jclass _cls, jlong handle, jstring j_urls) {
    (void)_cls;
    const char *urls = (*env)->GetStringUTFChars(env, j_urls, NULL);
    if (urls == NULL) return 1001;
    int rc = nomadfs_node_bootstrap(asNode(handle), urls);
    (*env)->ReleaseStringUTFChars(env, j_urls, urls);
    return rc;
}

JNIEXPORT jstring JNICALL
Java_net_nomadfs_NomadFs_put(JNIEnv *env, jclass _cls, jlong handle, jstring j_path) {
    (void)_cls;
    const char *path = (*env)->GetStringUTFChars(env, j_path, NULL);
    if (path == NULL) return NULL;
    char *cid = nomadfs_put_file(asNode(handle), path);
    (*env)->ReleaseStringUTFChars(env, j_path, path);
    if (cid == NULL) return NULL;

    jstring result = (*env)->NewStringUTF(env, cid);
    nomadfs_free(cid);
    return result;
}

JNIEXPORT jint JNICALL
Java_net_nomadfs_NomadFs_get(JNIEnv *env, jclass _cls, jlong handle, jstring j_cid, jstring j_out) {
    (void)_cls;
    const char *cid = (*env)->GetStringUTFChars(env, j_cid, NULL);
    if (cid == NULL) return 1001;
    const char *out = (*env)->GetStringUTFChars(env, j_out, NULL);
    if (out == NULL) {
        (*env)->ReleaseStringUTFChars(env, j_cid, cid);
        return 1001;
    }
    int rc = nomadfs_get_file(asNode(handle), cid, out);
    (*env)->ReleaseStringUTFChars(env, j_out, out);
    (*env)->ReleaseStringUTFChars(env, j_cid, cid);
    return rc;
}

JNIEXPORT jstring JNICALL
Java_net_nomadfs_NomadFs_deviceId(JNIEnv *env, jclass _cls, jlong handle) {
    (void)_cls;
    unsigned char id[65];
    if (nomadfs_node_device_id(asNode(handle), id, sizeof(id)) != 0) return NULL;
    id[64] = 0;
    return (*env)->NewStringUTF(env, (const char *)id);
}

JNIEXPORT jlong JNICALL
Java_net_nomadfs_NomadFs_newCancel(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return (jlong)(intptr_t)nomadfs_cancel_new();
}

JNIEXPORT void JNICALL
Java_net_nomadfs_NomadFs_setCancel(JNIEnv *env, jclass cls, jlong token) {
    (void)env;
    (void)cls;
    nomadfs_cancel_set((NomadCancel *)(intptr_t)token);
}

JNIEXPORT void JNICALL
Java_net_nomadfs_NomadFs_freeCancel(JNIEnv *env, jclass cls, jlong token) {
    (void)env;
    (void)cls;
    nomadfs_cancel_free((NomadCancel *)(intptr_t)token);
}

struct FolderProgress {
    JNIEnv *env;
    jobject listener;
    jmethodID method;
    NomadCancel *cancel;
};

static void reportFolderProgress(void *ctx, uint32_t files_done, uint32_t files_total,
                                 uint64_t bytes_done, uint64_t bytes_total) {
    struct FolderProgress *progress = ctx;
    JNIEnv *env = progress->env;
    if ((*env)->ExceptionCheck(env)) return;
    (*env)->CallVoidMethod(env, progress->listener, progress->method,
                           (jint)files_done, (jint)files_total, (jlong)bytes_done, (jlong)bytes_total);
    if ((*env)->ExceptionCheck(env)) nomadfs_cancel_set(progress->cancel);
}

JNIEXPORT jint JNICALL
Java_net_nomadfs_NomadFs_downloadFolder(JNIEnv *env, jclass _cls, jlong handle,
                                       jbyteArray j_source, jbyteArray j_peer,
                                       jbyteArray j_out, jlong token, jobject j_progress,
                                       jobjectArray j_summary) {
    (void)_cls;
    /* Java supplies NUL-terminated standard UTF-8, including non-BMP paths. */
    jbyte *source = NULL, *peer = NULL, *out = NULL;
    char *summary = NULL;
    int rc = NOMADFS_INTERNAL_ERROR;
    NomadCancel *cancel = (NomadCancel *)(intptr_t)token;
    /* The blocking copy invokes progress inline on this JNI thread. */
    struct FolderProgress progress = { env, j_progress, NULL, cancel };
    nomadfs_folder_progress_fn callback = NULL;
    if (j_progress != NULL) {
        jclass listener_class = (*env)->GetObjectClass(env, j_progress);
        if (listener_class == NULL) goto done;
        progress.method = (*env)->GetMethodID(env, listener_class, "onProgress", "(IIJJ)V");
        (*env)->DeleteLocalRef(env, listener_class);
        if (progress.method == NULL) goto done;
        callback = reportFolderProgress;
    }
    source = (*env)->GetByteArrayElements(env, j_source, NULL);
    if (source == NULL) goto done;
    if (j_peer != NULL) {
        peer = (*env)->GetByteArrayElements(env, j_peer, NULL);
        if (peer == NULL) goto done;
    }
    out = (*env)->GetByteArrayElements(env, j_out, NULL);
    if (out == NULL) goto done;
    if (peer == NULL) {
        rc = nomadfs_get_swarm_folder(asNode(handle), (const char *)source, (const char *)out,
                                     cancel, callback, &progress, &summary);
    } else {
        rc = nomadfs_get_share_folder(asNode(handle), (const char *)peer, (const char *)source,
                                     (const char *)out, cancel, callback, &progress, &summary);
    }
    if (summary != NULL && !(*env)->ExceptionCheck(env)) {
        jsize size = (jsize)strlen(summary);
        jbyteArray bytes = (*env)->NewByteArray(env, size);
        if (bytes != NULL) {
            (*env)->SetByteArrayRegion(env, bytes, 0, size, (const jbyte *)summary);
            if (!(*env)->ExceptionCheck(env)) (*env)->SetObjectArrayElement(env, j_summary, 0, bytes);
        }
    }
done:
    nomadfs_free(summary);
    if (out != NULL) (*env)->ReleaseByteArrayElements(env, j_out, out, JNI_ABORT);
    if (peer != NULL) (*env)->ReleaseByteArrayElements(env, j_peer, peer, JNI_ABORT);
    if (source != NULL) (*env)->ReleaseByteArrayElements(env, j_source, source, JNI_ABORT);
    return rc;
}

JNIEXPORT jint JNICALL
Java_net_nomadfs_NomadFs_cancelFolders(JNIEnv *env, jclass _cls, jlong handle) {
    (void)env;
    (void)_cls;
    return nomadfs_cancel_folders(asNode(handle));
}
