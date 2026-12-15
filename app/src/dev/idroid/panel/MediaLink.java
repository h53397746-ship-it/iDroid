// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idroid.panel;

import android.Manifest;
import android.app.Activity;
import android.content.ContentResolver;
import android.content.ContentUris;
import android.content.ContentValues;
import android.content.Context;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.net.Uri;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.EnumMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/**
 * Host-side bridge for Android MediaStore Photos, Videos, Audio, and file exports from iOS.
 * Serves length-prefixed JSON + binary streams over <home>/media.sock to the verified
 * iDroid Assistant binary (/dev/idroid-media), and backs AndroidFolder's virtual media folders
 * in iOS Files.app.
 */
final class MediaLink {
    private static final String TAG = "iDroid";
    private static final String PREF_KEY = "guestMediaBridge";
    static final int REQUEST = 398;

    private static final ThreadPoolExecutor workers = new ThreadPoolExecutor(
            3, 3, 0, TimeUnit.SECONDS, new ArrayBlockingQueue<>(8));
    private static final EnumMap<Device, LocalSocket> active = new EnumMap<>(Device.class);

    private MediaLink() { }

    private static SharedPreferences prefs(Context c) {
        return c.getSharedPreferences("panel", Context.MODE_PRIVATE);
    }

    static String[] requiredPermissions() {
        if (Build.VERSION.SDK_INT >= 33) {
            return new String[]{
                    Manifest.permission.READ_MEDIA_IMAGES,
                    Manifest.permission.READ_MEDIA_VIDEO,
                    Manifest.permission.READ_MEDIA_AUDIO,
            };
        }
        return new String[]{Manifest.permission.READ_EXTERNAL_STORAGE};
    }

    static boolean optedIn(Context c) {
        return prefs(c).getBoolean(PREF_KEY, false);
    }

    static boolean hasVisualPermission(Context c) {
        if (Build.VERSION.SDK_INT >= 33) {
            return c.checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
                    || c.checkSelfPermission(Manifest.permission.READ_MEDIA_VIDEO) == PackageManager.PERMISSION_GRANTED;
        }
        return c.checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED;
    }

    static boolean hasAudioPermission(Context c) {
        if (Build.VERSION.SDK_INT >= 33) {
            return c.checkSelfPermission(Manifest.permission.READ_MEDIA_AUDIO) == PackageManager.PERMISSION_GRANTED;
        }
        return c.checkSelfPermission(Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED;
    }

    static boolean hasAnyPermission(Context c) {
        return hasVisualPermission(c) || hasAudioPermission(c);
    }

    static boolean enabled(Context c) {
        return optedIn(c) && hasAnyPermission(c);
    }

    static void toggle(Activity a, boolean on) {
        if (on) {
            ArrayList<String> missing = new ArrayList<>();
            for (String p : requiredPermissions()) {
                if (a.checkSelfPermission(p) != PackageManager.PERMISSION_GRANTED) missing.add(p);
            }
            if (!missing.isEmpty()) {
                a.requestPermissions(missing.toArray(new String[0]), REQUEST);
                return;
            }
        }
        setOptIn(a, on);
    }

    static void setOptIn(Context c, boolean on) {
        prefs(c).edit().putBoolean(PREF_KEY, on).apply();
        Device device = Device.current(c);
        if (on && hasAnyPermission(c)) {
            new Thread(() -> {
                start(c, device);
                AndroidFolder.start(c, device);
            }, "Start media bridge").start();
        } else {
            stop(device);
            new Thread(() -> AndroidFolder.start(c, device), "Refresh folder bridge").start();
        }
    }

    static synchronized void stop(Device device) {
        LocalSocket socket = active.remove(device);
        if (socket == null) return;
        try {
            android.system.Os.shutdown(socket.getFileDescriptor(), android.system.OsConstants.SHUT_RDWR);
        } catch (android.system.ErrnoException e) {
            Log.w(TAG, "Cannot shut down media listener", e);
        }
    }

    static synchronized void start(Context context, Device device) {
        if (!device.ios()) return;
        Context app = context.getApplicationContext();
        // Always allow starting media.sock so iOS->Android export ("put_file") works even
        // before gallery read permissions are granted; gallery reads check enabled(app).
        File home = device.home(app);
        File path = new File(home, "media.sock");
        if (active.containsKey(device) && path.exists()) return;
        stop(device);
        File helperDir = new File(home, "telephony-helper");
        if (GuestFiles.copy(app, InstallJobs.HELPER, helperDir) == 0) return;
        path.delete();
        LocalSocket socket = new LocalSocket(LocalSocket.SOCKET_STREAM);
        LocalServerSocket server;
        try {
            socket.bind(new LocalSocketAddress(path.getPath(), LocalSocketAddress.Namespace.FILESYSTEM));
            server = new LocalServerSocket(socket.getFileDescriptor());
        } catch (IOException e) {
            try { socket.close(); } catch (IOException close) { e.addSuppressed(close); }
            Log.e(TAG, "Cannot start media listener", e);
            return;
        }
        active.put(device, socket);
        new Thread(() -> {
            try {
                for (;;) {
                    LocalSocket client = server.accept();
                    try {
                        workers.execute(() -> serve(app, client));
                    } catch (RejectedExecutionException busy) {
                        try { client.close(); } catch (IOException ignored) { }
                    }
                }
            } catch (IOException e) {
                synchronized (MediaLink.class) {
                    if (active.remove(device, socket)) Log.e(TAG, "Media listener stopped", e);
                }
            } finally {
                try { socket.close(); } catch (IOException ignored) { }
            }
        }, "Media bridge " + device.name()).start();
    }

    private static void sendJson(DataOutputStream out, JSONObject obj) throws IOException {
        byte[] b = obj.toString().getBytes(StandardCharsets.UTF_8);
        out.writeInt(b.length);
        out.write(b);
    }

    private static void serve(Context app, LocalSocket client) {
        try (LocalSocket c = client) {
            if (c.getPeerCredentials().getUid() != android.os.Process.myUid()) return;
            c.setSoTimeout(30_000);
            DataInputStream in = new DataInputStream(new BufferedInputStream(c.getInputStream()));
            DataOutputStream out = new DataOutputStream(new BufferedOutputStream(c.getOutputStream()));
            int size = in.readInt();
            if (size <= 0 || size > 65536) return;
            byte[] raw = new byte[size];
            in.readFully(raw);
            JSONObject req = new JSONObject(new String(raw, StandardCharsets.UTF_8));
            String op = req.optString("op", "");
            switch (op) {
                case "status":
                    sendJson(out, new JSONObject()
                            .put("optedIn", optedIn(app))
                            .put("visual", hasVisualPermission(app))
                            .put("audio", hasAudioPermission(app)));
                    break;
                case "list_media":
                    if (!enabled(app) || !hasVisualPermission(app)) {
                        sendJson(out, new JSONObject().put("error", "permission"));
                    } else {
                        sendJson(out, new JSONObject().put("items", queryVisualItems(app, null, req.optInt("limit", 100))));
                    }
                    break;
                case "get_media":
                    if (!enabled(app) || !hasVisualPermission(app)) {
                        sendJson(out, new JSONObject().put("error", "permission"));
                    } else {
                        streamMediaItem(app, req.optString("id", ""), out);
                    }
                    break;
                case "put_file":
                    receiveExportFile(app, req, in, out);
                    break;
                default:
                    sendJson(out, new JSONObject().put("error", "unknown_op"));
                    break;
            }
            out.flush();
        } catch (IOException | JSONException | RuntimeException e) {
            Log.w(TAG, "Media request failed", e);
        }
    }

    static Uri resolveMediaUri(Context app, String token) {
        if (token == null) return null;
        try {
            if (token.startsWith("@img:")) {
                if (!enabled(app) || !hasVisualPermission(app)) return null;
                return ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                        Long.parseLong(token.substring(5)));
            }
            if (token.startsWith("@vid:")) {
                if (!enabled(app) || !hasVisualPermission(app)) return null;
                return ContentUris.withAppendedId(MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                        Long.parseLong(token.substring(5)));
            }
            if (token.startsWith("@aud:")) {
                if (!enabled(app) || !hasAudioPermission(app)) return null;
                return ContentUris.withAppendedId(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI,
                        Long.parseLong(token.substring(5)));
            }
        } catch (NumberFormatException ignored) { }
        return null;
    }

    static JSONObject querySingleMediaMeta(Context app, String token) throws JSONException {
        Uri uri = resolveMediaUri(app, token);
        if (uri == null) return null;
        String[] cols = {
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.SIZE,
                MediaStore.MediaColumns.DATE_MODIFIED,
                MediaStore.MediaColumns.MIME_TYPE,
        };
        try (Cursor c = app.getContentResolver().query(uri, cols, null, null, null)) {
            if (c != null && c.moveToFirst()) {
                String name = c.getString(0);
                if (name == null || name.isEmpty()) name = token.substring(1).replace(':', '_');
                long sz = c.isNull(1) ? 0L : c.getLong(1);
                long modSec = c.isNull(2) ? 0L : c.getLong(2);
                String mime = c.isNull(3) ? "application/octet-stream" : c.getString(3);
                return new JSONObject()
                        .put("id", token)
                        .put("name", name)
                        .put("folder", false)
                        .put("size", sz)
                        .put("modified", modSec * 1000L)
                        .put("mime", mime);
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot query single media item", e);
        }
        return null;
    }

    static JSONArray queryVisualBuckets(Context app) throws JSONException {
        Map<String, String> buckets = new LinkedHashMap<>();
        if (enabled(app) && hasVisualPermission(app)) {
            collectBuckets(app, MediaStore.Images.Media.EXTERNAL_CONTENT_URI, buckets);
            collectBuckets(app, MediaStore.Video.Media.EXTERNAL_CONTENT_URI, buckets);
        }
        JSONArray out = new JSONArray();
        for (Map.Entry<String, String> e : buckets.entrySet()) {
            out.put(new JSONObject()
                    .put("id", "@bucket:" + e.getKey())
                    .put("name", e.getValue())
                    .put("folder", true));
        }
        return out;
    }

    private static void collectBuckets(Context app, Uri base, Map<String, String> out) {
        if (Build.VERSION.SDK_INT < 29) {
            out.put("all", "All Photos & Videos");
            return;
        }
        String[] cols = {MediaStore.MediaColumns.BUCKET_ID, MediaStore.MediaColumns.BUCKET_DISPLAY_NAME};
        try (Cursor c = app.getContentResolver().query(base, cols, null, null,
                MediaStore.MediaColumns.DATE_MODIFIED + " DESC")) {
            if (c != null) {
                while (c.moveToNext() && out.size() < 64) {
                    String id = c.getString(0);
                    String name = c.getString(1);
                    if (id == null || id.isEmpty()) continue;
                    if (name == null || name.isEmpty()) name = "Album " + id;
                    if (!out.containsKey(id)) out.put(id, name);
                }
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot enumerate media buckets", e);
        }
    }

    static JSONArray queryVisualItems(Context app, String bucketId, int limit) throws JSONException {
        List<JSONObject> merged = new ArrayList<>();
        int cap = Math.max(1, Math.min(limit, 500));
        if (enabled(app) && hasVisualPermission(app)) {
            collectMediaRows(app, MediaStore.Images.Media.EXTERNAL_CONTENT_URI, "@img:", "image", bucketId, cap, merged);
            collectMediaRows(app, MediaStore.Video.Media.EXTERNAL_CONTENT_URI, "@vid:", "video", bucketId, cap, merged);
        }
        Collections.sort(merged, (a, b) -> Long.compare(b.optLong("modified"), a.optLong("modified")));
        JSONArray out = new JSONArray();
        for (int i = 0; i < merged.size() && i < cap; i++) out.put(merged.get(i));
        return out;
    }

    static JSONArray queryAudioItems(Context app, int limit) throws JSONException {
        List<JSONObject> list = new ArrayList<>();
        int cap = Math.max(1, Math.min(limit, 500));
        if (enabled(app) && hasAudioPermission(app)) {
            collectMediaRows(app, MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, "@aud:", "audio", null, cap, list);
        }
        JSONArray out = new JSONArray();
        for (int i = 0; i < list.size() && i < cap; i++) out.put(list.get(i));
        return out;
    }

    private static void collectMediaRows(Context app, Uri base, String prefix, String kind,
                                         String bucketId, int cap, List<JSONObject> out) throws JSONException {
        boolean filterBucket = bucketId != null && !"all".equals(bucketId) && Build.VERSION.SDK_INT >= 29;
        String[] cols = Build.VERSION.SDK_INT >= 29
                ? new String[]{
                        MediaStore.MediaColumns._ID,
                        MediaStore.MediaColumns.DISPLAY_NAME,
                        MediaStore.MediaColumns.SIZE,
                        MediaStore.MediaColumns.DATE_MODIFIED,
                        MediaStore.MediaColumns.MIME_TYPE,
                        MediaStore.MediaColumns.BUCKET_DISPLAY_NAME}
                : new String[]{
                        MediaStore.MediaColumns._ID,
                        MediaStore.MediaColumns.DISPLAY_NAME,
                        MediaStore.MediaColumns.SIZE,
                        MediaStore.MediaColumns.DATE_MODIFIED,
                        MediaStore.MediaColumns.MIME_TYPE};
        String sel = filterBucket ? MediaStore.MediaColumns.BUCKET_ID + " = ?" : null;
        String[] args = filterBucket ? new String[]{bucketId} : null;
        try (Cursor c = app.getContentResolver().query(base, cols, sel, args,
                MediaStore.MediaColumns.DATE_MODIFIED + " DESC")) {
            if (c != null) {
                int n = 0;
                while (c.moveToNext() && n < cap) {
                    long id = c.getLong(0);
                    String name = c.getString(1);
                    if (name == null || name.isEmpty()) name = kind + "-" + id;
                    long sz = c.isNull(2) ? 0L : c.getLong(2);
                    if (sz <= 0) continue;
                    long modSec = c.isNull(3) ? 0L : c.getLong(3);
                    String mime = c.isNull(4) ? "" : c.getString(4);
                    String album = (cols.length > 5 && !c.isNull(5)) ? c.getString(5) : "";
                    out.add(new JSONObject()
                            .put("id", prefix + id)
                            .put("kind", kind)
                            .put("name", name)
                            .put("folder", false)
                            .put("size", sz)
                            .put("modified", modSec * 1000L)
                            .put("mime", mime)
                            .put("album", album));
                    n++;
                }
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot query MediaStore " + kind, e);
        }
    }

    private static void streamMediaItem(Context app, String token, DataOutputStream out)
            throws IOException, JSONException {
        JSONObject meta = querySingleMediaMeta(app, token);
        Uri uri = resolveMediaUri(app, token);
        if (meta == null || uri == null) {
            sendJson(out, new JSONObject().put("error", "missing"));
            return;
        }
        try (InputStream in = app.getContentResolver().openInputStream(uri)) {
            if (in == null) {
                sendJson(out, new JSONObject().put("error", "missing"));
                return;
            }
            sendJson(out, new JSONObject().put("item", meta));
            byte[] buf = new byte[65536];
            for (int n; (n = in.read(buf)) != -1; ) {
                out.writeInt(n);
                out.write(buf, 0, n);
            }
            out.writeInt(0);
        }
    }

    private static String safeExportName(String name) {
        if (name == null) return "idroid-export.bin";
        String clean = name.replace('/', '_').replace('\\', '_').trim();
        if (clean.isEmpty() || ".".equals(clean) || "..".equals(clean)) return "idroid-export.bin";
        return clean;
    }

    private static void receiveExportFile(Context app, JSONObject req, DataInputStream in,
                                          DataOutputStream out) throws IOException, JSONException {
        String name = safeExportName(req.optString("name", "file"));
        String target = req.optString("target", "downloads"); // "downloads" or "pictures"
        String mime = req.optString("mime", "application/octet-stream");
        ContentResolver resolver = app.getContentResolver();

        if (Build.VERSION.SDK_INT >= 29) {
            boolean pic = "pictures".equals(target);
            boolean vid = pic && mime.startsWith("video/");
            Uri collection = pic
                    ? (vid ? MediaStore.Video.Media.EXTERNAL_CONTENT_URI : MediaStore.Images.Media.EXTERNAL_CONTENT_URI)
                    : MediaStore.Downloads.EXTERNAL_CONTENT_URI;
            String relPath = pic
                    ? ((vid ? Environment.DIRECTORY_MOVIES : Environment.DIRECTORY_PICTURES) + "/iDroid")
                    : (Environment.DIRECTORY_DOWNLOADS + "/iDroid");
            ContentValues values = new ContentValues();
            values.put(MediaStore.MediaColumns.DISPLAY_NAME, name);
            values.put(MediaStore.MediaColumns.MIME_TYPE, mime);
            values.put(MediaStore.MediaColumns.RELATIVE_PATH, relPath);
            values.put(MediaStore.MediaColumns.IS_PENDING, 1);
            Uri inserted = resolver.insert(collection, values);
            if (inserted == null) {
                drainChunks(in, null);
                sendJson(out, new JSONObject().put("error", "insert_failed"));
                return;
            }
            boolean ok = false;
            try (OutputStream dst = resolver.openOutputStream(inserted)) {
                if (dst == null) throw new IOException("No output stream");
                drainChunks(in, dst);
                ContentValues done = new ContentValues();
                done.put(MediaStore.MediaColumns.IS_PENDING, 0);
                resolver.update(inserted, done, null, null);
                ok = true;
                sendJson(out, new JSONObject().put("ok", true).put("location", relPath + "/" + name));
            } finally {
                if (!ok) resolver.delete(inserted, null, null);
            }
            return;
        }

        File dir = new File(Environment.getExternalStoragePublicDirectory(
                "pictures".equals(target) ? Environment.DIRECTORY_PICTURES : Environment.DIRECTORY_DOWNLOADS), "iDroid");
        dir.mkdirs();
        File dstFile = new File(dir, name);
        try (OutputStream dst = new FileOutputStream(dstFile)) {
            drainChunks(in, dst);
            sendJson(out, new JSONObject().put("ok", true).put("location", dstFile.getPath()));
        }
    }

    private static void drainChunks(DataInputStream in, OutputStream dst) throws IOException {
        byte[] buf = new byte[65536];
        long total = 0;
        for (;;) {
            int chunk = in.readInt();
            if (chunk == 0) break;
            if (chunk < 0 || chunk > (4 << 20) || total + chunk > (2L << 30))
                throw new IOException("Invalid export chunk");
            int left = chunk;
            while (left > 0) {
                int step = Math.min(left, buf.length);
                in.readFully(buf, 0, step);
                if (dst != null) dst.write(buf, 0, step);
                left -= step;
            }
            total += chunk;
        }
    }
}
