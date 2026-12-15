// SPDX-License-Identifier: GPL-3.0-or-later

package dev.idroid.panel;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayDeque;

/**
 * Priority-ordered outgoing queue and wire framer for PanelLink.
 *
 * Touch, pointer, key, and orientation events are queued ahead of high-rate motion sensor
 * samples, and TIME packets are emitted strictly in wire order when draining so priority
 * reordering can never misassociate a timestamp with the wrong event.
 */
final class PanelOutbox {
    static final int TIME = 0x4D544449;  // 'IDTM'
    static final int TIME_SIZE = 20;
    static final int MAX_SENSOR_BACKLOG = 8;

    private static final int POOL_CAP = 64;

    static final class Event {
        boolean hasTime;
        long nanos;
        final byte[] buf = new byte[48];
        byte[] large;
        int len;

        void set(boolean hasTime, long nanos, byte[] payload) {
            this.hasTime = hasTime;
            this.nanos = nanos;
            this.len = payload.length;
            if (payload.length <= buf.length) {
                this.large = null;
                System.arraycopy(payload, 0, buf, 0, payload.length);
            } else {
                this.large = payload;
            }
        }

        void set20(boolean hasTime, long nanos, int w0, int w1, int w2, int w3, int w4) {
            this.hasTime = hasTime;
            this.nanos = nanos;
            this.large = null;
            this.len = 20;
            putLe32(buf, 0, w0);
            putLe32(buf, 4, w1);
            putLe32(buf, 8, w2);
            putLe32(buf, 12, w3);
            putLe32(buf, 16, w4);
        }

        byte[] data() {
            return large != null ? large : buf;
        }
    }

    private static void putLe32(byte[] dst, int off, int v) {
        dst[off] = (byte) v;
        dst[off + 1] = (byte) (v >>> 8);
        dst[off + 2] = (byte) (v >>> 16);
        dst[off + 3] = (byte) (v >>> 24);
    }

    private final ArrayDeque<Event> inputQueue = new ArrayDeque<>();
    private final ArrayDeque<Event> sensorQueue = new ArrayDeque<>();
    private final ArrayDeque<Event> pool = new ArrayDeque<>(POOL_CAP);
    private long sentTime;

    private Event obtain() {
        Event e = pool.pollFirst();
        return e != null ? e : new Event();
    }

    private void recycle(Event e) {
        e.large = null;
        if (pool.size() < POOL_CAP) pool.addLast(e);
    }

    void enqueueInput(boolean hasTime, long nanos, byte[] payload) {
        Event e = obtain();
        e.set(hasTime, nanos, payload);
        inputQueue.addLast(e);
    }

    void enqueueInput20(boolean hasTime, long nanos, int w0, int w1, int w2, int w3, int w4) {
        Event e = obtain();
        e.set20(hasTime, nanos, w0, w1, w2, w3, w4);
        inputQueue.addLast(e);
    }

    boolean enqueueSensor(long nanos, byte[] payload) {
        if (sensorQueue.size() > MAX_SENSOR_BACKLOG) return false;
        Event e = obtain();
        e.set(true, nanos, payload);
        sensorQueue.addLast(e);
        return true;
    }

    boolean enqueueSensor20(long nanos, int w0, int w1, int w2, int w3, int w4) {
        if (sensorQueue.size() > MAX_SENSOR_BACKLOG) return false;
        Event e = obtain();
        e.set20(true, nanos, w0, w1, w2, w3, w4);
        sensorQueue.addLast(e);
        return true;
    }

    boolean isEmpty() {
        return inputQueue.isEmpty() && sensorQueue.isEmpty();
    }

    void reset() {
        while (!inputQueue.isEmpty()) recycle(inputQueue.pollFirst());
        while (!sensorQueue.isEmpty()) recycle(sensorQueue.pollFirst());
        sentTime = 0;
    }

    /**
     * Drains one priority-ordered batch (input before sensors) into `batch`, framing any
     * required TIME packets in the exact order events will be written to the socket.
     *
     * Requires `batch.length` to be at least `TIME_SIZE + max_payload_size` (68 bytes).
     */
    int drainBatch(byte[] batch) {
        ArrayDeque<Event> q = !inputQueue.isEmpty() ? inputQueue : sensorQueue;
        int len = 0;
        while (!q.isEmpty()) {
            Event next = q.peekFirst();
            boolean emitTime = next.hasTime && next.nanos != sentTime;
            int need = (emitTime ? TIME_SIZE : 0) + next.len;
            if (len > 0 && len + need > batch.length) break;
            if (need > batch.length) {
                throw new IllegalArgumentException("batch buffer too small: " + batch.length + " < " + need);
            }
            q.pollFirst();
            if (emitTime) {
                ByteBuffer.wrap(batch, len, TIME_SIZE).order(ByteOrder.LITTLE_ENDIAN)
                        .putInt(TIME).putLong(next.nanos).putLong(0);
                len += TIME_SIZE;
                sentTime = next.nanos;
            }
            System.arraycopy(next.data(), 0, batch, len, next.len);
            len += next.len;
            recycle(next);
        }
        return len;
    }
}
