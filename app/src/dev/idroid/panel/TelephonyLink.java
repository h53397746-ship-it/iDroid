// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idroid.panel;

import android.Manifest;
import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.media.AudioManager;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.net.Uri;
import android.os.Build;
import android.provider.CallLog;
import android.provider.ContactsContract;
import android.telecom.TelecomManager;
import android.telephony.SmsManager;
import android.telephony.TelephonyManager;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.EnumMap;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/**
 * Host-side bridge for Android SIM/carrier status, outgoing/active phone calls, call history,
 * threaded SMS conversations, SMS sending, and contacts. Serves length-prefixed JSON over
 * <home>/telephony.sock exclusively to verified guest telephony clients (/dev/idroid-telephony).
 */
final class TelephonyLink {
    private static final String TAG = "iDroid";
    private static final String PREF_KEY = "guestTelephony";
    static final int REQUEST = 397;
    private static final String[] PERMISSIONS = {
            Manifest.permission.READ_PHONE_STATE,
            Manifest.permission.CALL_PHONE,
            Manifest.permission.ANSWER_PHONE_CALLS,
            Manifest.permission.READ_CALL_LOG,
            Manifest.permission.READ_SMS,
            Manifest.permission.SEND_SMS,
            Manifest.permission.READ_CONTACTS,
    };

    private static final ThreadPoolExecutor workers = new ThreadPoolExecutor(
            3, 3, 0, TimeUnit.SECONDS, new ArrayBlockingQueue<>(12));
    private static final EnumMap<Device, LocalSocket> active = new EnumMap<>(Device.class);

    private TelephonyLink() { }

    private static SharedPreferences prefs(Context c) {
        return c.getSharedPreferences("panel", Context.MODE_PRIVATE);
    }

    static boolean optedIn(Context c) {
        return prefs(c).getBoolean(PREF_KEY, false);
    }

    static boolean hasPermission(Context c, String perm) {
        return c.checkSelfPermission(perm) == PackageManager.PERMISSION_GRANTED;
    }

    static boolean hasAnyPermission(Context c) {
        for (String p : PERMISSIONS) {
            if (hasPermission(c, p)) return true;
        }
        return false;
    }

    static boolean enabled(Context c) {
        return optedIn(c) && hasAnyPermission(c);
    }

    @SuppressLint("MissingPermission")
    static String quickCallState(Context c) {
        if (!hasPermission(c, Manifest.permission.READ_PHONE_STATE)) return "idle";
        TelephonyManager tm = c.getSystemService(TelephonyManager.class);
        if (tm == null) return "idle";
        try {
            int cs = tm.getCallState();
            if (cs == TelephonyManager.CALL_STATE_RINGING) return "ringing";
            if (cs == TelephonyManager.CALL_STATE_OFFHOOK) return "offhook";
        } catch (SecurityException ignored) { }
        return "idle";
    }

    static boolean quickControl(Context c, String action, boolean on) {
        try {
            JSONObject res = controlCall(c.getApplicationContext(), action, on);
            return res.optBoolean("ok", false);
        } catch (JSONException e) {
            return false;
        }
    }

    static void toggle(Activity a, boolean on) {
        if (on) {
            ArrayList<String> missing = new ArrayList<>();
            for (String p : PERMISSIONS) {
                if (!hasPermission(a, p)) missing.add(p);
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
            new Thread(() -> start(c, device), "Start telephony bridge").start();
        } else {
            stop(device);
        }
    }

    static synchronized void stop(Device device) {
        LocalSocket socket = active.remove(device);
        if (socket == null) return;
        try {
            android.system.Os.shutdown(socket.getFileDescriptor(), android.system.OsConstants.SHUT_RDWR);
        } catch (android.system.ErrnoException e) {
            Log.w(TAG, "Cannot shut down telephony listener", e);
        }
    }

    static synchronized void start(Context context, Device device) {
        if (!device.ios()) return;
        Context app = context.getApplicationContext();
        if (!enabled(app)) {
            stop(device);
            return;
        }
        File home = device.home(app);
        File path = new File(home, "telephony.sock");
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
            Log.e(TAG, "Cannot start telephony listener", e);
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
                synchronized (TelephonyLink.class) {
                    if (active.remove(device, socket)) Log.e(TAG, "Telephony listener stopped", e);
                }
            } finally {
                try { socket.close(); } catch (IOException ignored) { }
            }
        }, "Telephony bridge " + device.name()).start();
    }

    private static void serve(Context app, LocalSocket client) {
        try (LocalSocket c = client) {
            if (c.getPeerCredentials().getUid() != android.os.Process.myUid()) return;
            c.setSoTimeout(15_000);
            DataInputStream in = new DataInputStream(new BufferedInputStream(c.getInputStream()));
            DataOutputStream out = new DataOutputStream(new BufferedOutputStream(c.getOutputStream()));
            int size = in.readInt();
            if (size <= 0 || size > 65536) return;
            byte[] raw = new byte[size];
            in.readFully(raw);
            JSONObject req = new JSONObject(new String(raw, StandardCharsets.UTF_8));
            String op = req.optString("op", "");
            JSONObject reply;
            switch (op) {
                case "status":
                    reply = status(app);
                    break;
                case "call":
                    reply = placeCall(app, req.optString("number", ""));
                    break;
                case "call_control":
                    reply = controlCall(app, req.optString("action", ""), req.optBoolean("on", false));
                    break;
                case "call_log":
                    reply = listCallLog(app, req.optInt("limit", 60));
                    break;
                case "sms_list":
                    reply = listSms(app, req.optInt("limit", 50));
                    break;
                case "sms_threads":
                    reply = listSmsThreads(app, req.optInt("limit", 60));
                    break;
                case "sms_thread":
                    reply = listSmsForThread(app, req.optLong("threadId", -1),
                            req.optString("address", ""), req.optInt("limit", 120));
                    break;
                case "sms_send":
                    reply = sendSms(app, req.optString("to", ""), req.optString("body", ""));
                    break;
                case "contacts_list":
                    reply = listContacts(app, req.optInt("limit", 400));
                    break;
                default:
                    reply = error("unknown_op");
                    break;
            }
            byte[] payload = reply.toString().getBytes(StandardCharsets.UTF_8);
            out.writeInt(payload.length);
            out.write(payload);
            out.flush();
        } catch (IOException | JSONException e) {
            Log.w(TAG, "Telephony request failed", e);
        }
    }

    private static JSONObject error(String code) throws JSONException {
        return new JSONObject().put("error", code);
    }

    @SuppressLint({"MissingPermission", "HardwareIds"})
    private static JSONObject status(Context app) throws JSONException {
        JSONObject out = new JSONObject();
        JSONObject perms = new JSONObject()
                .put("phoneState", hasPermission(app, Manifest.permission.READ_PHONE_STATE))
                .put("callPhone", hasPermission(app, Manifest.permission.CALL_PHONE))
                .put("answerCalls", hasPermission(app, Manifest.permission.ANSWER_PHONE_CALLS))
                .put("callLog", hasPermission(app, Manifest.permission.READ_CALL_LOG))
                .put("readSms", hasPermission(app, Manifest.permission.READ_SMS))
                .put("sendSms", hasPermission(app, Manifest.permission.SEND_SMS))
                .put("contacts", hasPermission(app, Manifest.permission.READ_CONTACTS));
        out.put("perms", perms);

        AudioManager am = app.getSystemService(AudioManager.class);
        out.put("speakerOn", am != null && am.isSpeakerphoneOn());

        TelephonyManager tm = app.getSystemService(TelephonyManager.class);
        if (tm == null) {
            return out.put("simReady", false).put("simState", "unavailable")
                    .put("carrier", "").put("networkType", "").put("callState", "idle");
        }
        int state = tm.getSimState();
        out.put("simReady", state == TelephonyManager.SIM_STATE_READY);
        out.put("simState", simStateName(state));
        String carrier = tm.getNetworkOperatorName();
        if (carrier == null || carrier.isEmpty()) carrier = tm.getSimOperatorName();
        out.put("carrier", carrier != null ? carrier : "");

        String netType = "";
        String callState = "idle";
        if (hasPermission(app, Manifest.permission.READ_PHONE_STATE)) {
            try {
                int type = Build.VERSION.SDK_INT >= 24 ? tm.getDataNetworkType() : tm.getNetworkType();
                netType = networkTypeName(type);
            } catch (SecurityException ignored) { }
            try {
                int cs = tm.getCallState();
                if (cs == TelephonyManager.CALL_STATE_RINGING) callState = "ringing";
                else if (cs == TelephonyManager.CALL_STATE_OFFHOOK) callState = "offhook";
            } catch (SecurityException ignored) { }
        } else {
            TelecomManager tcm = app.getSystemService(TelecomManager.class);
            if (tcm != null && hasPermission(app, Manifest.permission.READ_PHONE_STATE)) {
                try {
                    if (tcm.isInCall()) callState = "offhook";
                } catch (SecurityException ignored) { }
            }
        }
        out.put("networkType", netType);
        out.put("callState", callState);
        return out;
    }

    private static String simStateName(int state) {
        switch (state) {
            case TelephonyManager.SIM_STATE_READY: return "ready";
            case TelephonyManager.SIM_STATE_ABSENT: return "absent";
            case TelephonyManager.SIM_STATE_PIN_REQUIRED: return "pin_required";
            case TelephonyManager.SIM_STATE_PUK_REQUIRED: return "puk_required";
            case TelephonyManager.SIM_STATE_NETWORK_LOCKED: return "network_locked";
            case TelephonyManager.SIM_STATE_NOT_READY: return "not_ready";
            default: return "unknown";
        }
    }

    private static String networkTypeName(int type) {
        switch (type) {
            case TelephonyManager.NETWORK_TYPE_NR: return "5G";
            case TelephonyManager.NETWORK_TYPE_LTE: return "LTE";
            case TelephonyManager.NETWORK_TYPE_HSPAP:
            case TelephonyManager.NETWORK_TYPE_HSPA:
            case TelephonyManager.NETWORK_TYPE_HSDPA:
            case TelephonyManager.NETWORK_TYPE_HSUPA:
            case TelephonyManager.NETWORK_TYPE_UMTS: return "3G";
            case TelephonyManager.NETWORK_TYPE_EDGE:
            case TelephonyManager.NETWORK_TYPE_GPRS: return "2G";
            default: return "";
        }
    }

    private static String sanitizeNumber(String raw) {
        if (raw == null) return "";
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < raw.length() && sb.length() < 32; i++) {
            char ch = raw.charAt(i);
            if ((ch >= '0' && ch <= '9') || ch == '+' || ch == '*' || ch == '#' || ch == ',') {
                sb.append(ch);
            }
        }
        return sb.toString();
    }

    private static String normalizePeerKey(String addr) {
        if (addr == null) return "";
        StringBuilder digits = new StringBuilder();
        for (int i = 0; i < addr.length(); i++) {
            char c = addr.charAt(i);
            if (c >= '0' && c <= '9') digits.append(c);
        }
        if (digits.length() >= 7) {
            int start = Math.max(0, digits.length() - 10);
            return digits.substring(start);
        }
        return addr.trim().toLowerCase();
    }

    @SuppressLint("MissingPermission")
    private static JSONObject placeCall(Context app, String rawNumber) throws JSONException {
        String number = sanitizeNumber(rawNumber);
        if (number.isEmpty()) return error("invalid_number");
        boolean direct = hasPermission(app, Manifest.permission.CALL_PHONE);
        Intent intent = new Intent(direct ? Intent.ACTION_CALL : Intent.ACTION_DIAL,
                Uri.fromParts("tel", number, null));
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            app.startActivity(intent);
            return new JSONObject().put("ok", true).put("direct", direct);
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot place call", e);
            return error("call_failed");
        }
    }

    @SuppressLint("MissingPermission")
    private static JSONObject controlCall(Context app, String action, boolean on) throws JSONException {
        TelecomManager tcm = app.getSystemService(TelecomManager.class);
        if ("answer".equals(action)) {
            if (tcm == null || !hasPermission(app, Manifest.permission.ANSWER_PHONE_CALLS))
                return error("permission");
            try {
                tcm.acceptRingingCall();
                return new JSONObject().put("ok", true);
            } catch (RuntimeException e) {
                Log.w(TAG, "Cannot answer call", e);
                return error("answer_failed");
            }
        }
        if ("end".equals(action)) {
            if (tcm == null || Build.VERSION.SDK_INT < 28
                    || !hasPermission(app, Manifest.permission.ANSWER_PHONE_CALLS))
                return error("permission");
            try {
                boolean ended = tcm.endCall();
                return new JSONObject().put("ok", ended);
            } catch (RuntimeException e) {
                Log.w(TAG, "Cannot end call", e);
                return error("end_failed");
            }
        }
        if ("speaker".equals(action)) {
            AudioManager am = app.getSystemService(AudioManager.class);
            if (am == null) return error("audio_unavailable");
            am.setSpeakerphoneOn(on);
            return new JSONObject().put("ok", true).put("speakerOn", am.isSpeakerphoneOn());
        }
        if ("show".equals(action)) {
            if (tcm != null && hasPermission(app, Manifest.permission.READ_PHONE_STATE)) {
                try {
                    tcm.showInCallScreen(false);
                    return new JSONObject().put("ok", true);
                } catch (RuntimeException ignored) { }
            }
            return error("unavailable");
        }
        return error("unknown_action");
    }

    private static String lookupContactCached(Context app, String address, Map<String, String> cache) {
        if (address == null || address.isEmpty()) return "";
        String cached = cache.get(address);
        if (cached != null) return cached;
        String resolved = "";
        if (hasPermission(app, Manifest.permission.READ_CONTACTS)) {
            Uri lookup = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(address));
            try (Cursor c = app.getContentResolver().query(lookup,
                    new String[]{ContactsContract.PhoneLookup.DISPLAY_NAME}, null, null, null)) {
                if (c != null && c.moveToFirst()) {
                    String name = c.getString(0);
                    if (name != null) resolved = name;
                }
            } catch (RuntimeException ignored) { }
        }
        cache.put(address, resolved);
        return resolved;
    }

    private static JSONObject listCallLog(Context app, int limit) throws JSONException {
        if (!hasPermission(app, Manifest.permission.READ_CALL_LOG)) return error("permission");
        int cap = Math.max(1, Math.min(limit, 100));
        JSONArray calls = new JSONArray();
        Map<String, String> names = new HashMap<>();
        String[] cols = {
                CallLog.Calls._ID,
                CallLog.Calls.NUMBER,
                CallLog.Calls.CACHED_NAME,
                CallLog.Calls.TYPE,
                CallLog.Calls.DATE,
                CallLog.Calls.DURATION,
        };
        try (Cursor c = app.getContentResolver().query(CallLog.Calls.CONTENT_URI, cols, null, null,
                CallLog.Calls.DATE + " DESC")) {
            if (c != null) {
                while (c.moveToNext() && calls.length() < cap) {
                    String num = c.isNull(1) ? "" : c.getString(1);
                    String cname = c.isNull(2) ? "" : c.getString(2);
                    if ((cname == null || cname.isEmpty()) && !num.isEmpty()) {
                        cname = lookupContactCached(app, num, names);
                    }
                    calls.put(new JSONObject()
                            .put("id", c.getLong(0))
                            .put("number", num != null ? num : "")
                            .put("contact", cname != null ? cname : "")
                            .put("type", c.getInt(3)) // 1=in, 2=out, 3=missed
                            .put("date", c.getLong(4))
                            .put("duration", c.getLong(5)));
                }
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot read call log", e);
            return error("call_log_failed");
        }
        return new JSONObject().put("calls", calls);
    }

    private static JSONObject listSms(Context app, int limit) throws JSONException {
        if (!hasPermission(app, Manifest.permission.READ_SMS)) return error("permission");
        int cap = Math.max(1, Math.min(limit, 100));
        JSONArray list = new JSONArray();
        Map<String, String> names = new HashMap<>();
        Uri uri = Uri.parse("content://sms");
        String[] cols = {"_id", "address", "body", "date", "type"};
        try (Cursor c = app.getContentResolver().query(uri, cols, null, null, "date DESC")) {
            if (c != null) {
                while (c.moveToNext() && list.length() < cap) {
                    String address = c.isNull(1) ? "" : c.getString(1);
                    String body = c.isNull(2) ? "" : c.getString(2);
                    list.put(new JSONObject()
                            .put("id", c.getLong(0))
                            .put("address", address)
                            .put("contact", lookupContactCached(app, address, names))
                            .put("body", body)
                            .put("date", c.getLong(3))
                            .put("type", c.getInt(4)));
                }
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot read SMS", e);
            return error("sms_read_failed");
        }
        return new JSONObject().put("messages", list);
    }

    private static JSONObject listSmsThreads(Context app, int limit) throws JSONException {
        if (!hasPermission(app, Manifest.permission.READ_SMS)) return error("permission");
        int cap = Math.max(1, Math.min(limit, 100));
        Map<String, JSONObject> threads = new LinkedHashMap<>();
        Map<String, String> names = new HashMap<>();
        Uri uri = Uri.parse("content://sms");
        String[] cols = {"_id", "thread_id", "address", "body", "date", "type", "read"};
        try (Cursor c = app.getContentResolver().query(uri, cols, null, null, "date DESC")) {
            if (c != null) {
                int scanned = 0;
                while (c.moveToNext() && threads.size() < cap && scanned < 1500) {
                    scanned++;
                    long tid = c.isNull(1) ? -1L : c.getLong(1);
                    String address = c.isNull(2) ? "" : c.getString(2);
                    if (address.isEmpty() && tid < 0) continue;
                    String key = tid > 0 ? ("t:" + tid) : ("a:" + normalizePeerKey(address));
                    boolean unread = !c.isNull(6) && c.getInt(6) == 0;
                    JSONObject existing = threads.get(key);
                    if (existing != null) {
                        if (unread) existing.put("unread", existing.optInt("unread") + 1);
                        continue;
                    }
                    String body = c.isNull(3) ? "" : c.getString(3);
                    threads.put(key, new JSONObject()
                            .put("threadId", tid)
                            .put("address", address)
                            .put("contact", lookupContactCached(app, address, names))
                            .put("snippet", body)
                            .put("date", c.getLong(4))
                            .put("type", c.getInt(5))
                            .put("unread", unread ? 1 : 0));
                }
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot read SMS threads", e);
            return error("sms_read_failed");
        }
        JSONArray out = new JSONArray();
        for (JSONObject t : threads.values()) out.put(t);
        return new JSONObject().put("threads", out);
    }

    private static JSONObject listSmsForThread(Context app, long threadId, String rawAddr, int limit)
            throws JSONException {
        if (!hasPermission(app, Manifest.permission.READ_SMS)) return error("permission");
        int cap = Math.max(1, Math.min(limit, 200));
        String normTarget = normalizePeerKey(rawAddr);
        if (threadId <= 0 && normTarget.isEmpty()) return new JSONObject().put("messages", new JSONArray());

        List<JSONObject> rows = new ArrayList<>();
        Uri uri = Uri.parse("content://sms");
        String[] cols = {"_id", "thread_id", "address", "body", "date", "type"};
        String sel = threadId > 0 ? "thread_id = ?" : null;
        String[] args = threadId > 0 ? new String[]{String.valueOf(threadId)} : null;
        try (Cursor c = app.getContentResolver().query(uri, cols, sel, args, "date DESC")) {
            if (c != null) {
                int scanned = 0;
                while (c.moveToNext() && rows.size() < cap && scanned < 2000) {
                    scanned++;
                    String addr = c.isNull(2) ? "" : c.getString(2);
                    if (threadId <= 0 && !normTarget.equals(normalizePeerKey(addr))) continue;
                    String body = c.isNull(3) ? "" : c.getString(3);
                    rows.add(new JSONObject()
                            .put("id", c.getLong(0))
                            .put("address", addr)
                            .put("body", body)
                            .put("date", c.getLong(4))
                            .put("type", c.getInt(5))); // 1=inbox, 2=sent
                }
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot read SMS thread", e);
            return error("sms_read_failed");
        }
        Collections.reverse(rows);
        JSONArray out = new JSONArray();
        for (JSONObject r : rows) out.put(r);
        Map<String, String> names = new HashMap<>();
        String contact = lookupContactCached(app, rawAddr, names);
        return new JSONObject().put("messages", out).put("contact", contact);
    }

    @SuppressLint("MissingPermission")
    private static JSONObject sendSms(Context app, String rawTo, String body) throws JSONException {
        if (!hasPermission(app, Manifest.permission.SEND_SMS)) return error("permission");
        String to = sanitizeNumber(rawTo);
        if (to.isEmpty()) return error("invalid_number");
        if (body == null || body.trim().isEmpty()) return error("empty_body");
        try {
            SmsManager sms = Build.VERSION.SDK_INT >= 31
                    ? app.getSystemService(SmsManager.class)
                    : SmsManager.getDefault();
            if (sms == null) return error("sms_unavailable");
            ArrayList<String> parts = sms.divideMessage(body);
            if (parts.size() <= 1) {
                sms.sendTextMessage(to, null, body, null, null);
            } else {
                sms.sendMultipartTextMessage(to, null, parts, null, null);
            }
            return new JSONObject().put("ok", true).put("date", System.currentTimeMillis());
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot send SMS", e);
            return error("sms_send_failed");
        }
    }

    private static JSONObject listContacts(Context app, int limit) throws JSONException {
        if (!hasPermission(app, Manifest.permission.READ_CONTACTS)) return error("permission");
        int cap = Math.max(1, Math.min(limit, 500));
        LinkedHashMap<Long, JSONObject> byId = new LinkedHashMap<>();
        String[] phoneCols = {
                ContactsContract.CommonDataKinds.Phone.CONTACT_ID,
                ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
                ContactsContract.CommonDataKinds.Phone.NUMBER,
        };
        try (Cursor c = app.getContentResolver().query(
                ContactsContract.CommonDataKinds.Phone.CONTENT_URI, phoneCols, null, null,
                ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME + " ASC")) {
            if (c != null) {
                while (c.moveToNext()) {
                    long cid = c.getLong(0);
                    String name = c.isNull(1) ? "" : c.getString(1);
                    String num = c.isNull(2) ? "" : c.getString(2).trim();
                    if (num.isEmpty()) continue;
                    JSONObject entry = byId.get(cid);
                    if (entry == null) {
                        if (byId.size() >= cap) continue;
                        entry = new JSONObject()
                                .put("id", cid)
                                .put("name", name != null ? name : "")
                                .put("phones", new JSONArray())
                                .put("emails", new JSONArray());
                        byId.put(cid, entry);
                    }
                    entry.getJSONArray("phones").put(num);
                }
            }
        } catch (RuntimeException e) {
            Log.w(TAG, "Cannot read contacts", e);
            return error("contacts_read_failed");
        }

        if (!byId.isEmpty()) {
            String[] emailCols = {
                    ContactsContract.CommonDataKinds.Email.CONTACT_ID,
                    ContactsContract.CommonDataKinds.Email.ADDRESS,
            };
            try (Cursor c = app.getContentResolver().query(
                    ContactsContract.CommonDataKinds.Email.CONTENT_URI, emailCols, null, null, null)) {
                if (c != null) {
                    while (c.moveToNext()) {
                        JSONObject entry = byId.get(c.getLong(0));
                        String mail = c.isNull(1) ? "" : c.getString(1).trim();
                        if (entry != null && !mail.isEmpty()) entry.getJSONArray("emails").put(mail);
                    }
                }
            } catch (RuntimeException ignored) { }
        }

        JSONArray list = new JSONArray();
        for (JSONObject obj : byId.values()) list.put(obj);
        return new JSONObject().put("contacts", list);
    }
}
