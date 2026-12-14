# Optional ProGuard rules for consumers.

# The native trampoline looks up this callback by name.
-keepclassmembers class * implements net.nomadfs.NomadFs$FolderProgress {
    public void onProgress(int, int, long, long);
}
-keepclassmembers interface net.nomadfs.NomadFs$FolderProgress {
    public void onProgress(int, int, long, long);
}
