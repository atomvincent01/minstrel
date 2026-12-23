package com.ryanheise.just_audio;

import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import androidx.media3.common.C;
import androidx.media3.datasource.BaseDataSource;
import androidx.media3.datasource.DataSpec;
import io.flutter.Log;
import io.flutter.plugin.common.MethodChannel;
import java.io.EOFException;
import java.io.IOException;
import java.io.InterruptedIOException;
import java.nio.ByteBuffer;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;

/** Reads the current queue entry directly from Dart on Media3's loader thread. */
final class CacheDataSource extends BaseDataSource {
    private final MethodChannel channel;
    private final Handler handler;
    private String reader;
    private Uri uri;
    private String contentType;
    private long remaining;
    private ByteBuffer chunk;

    CacheDataSource(MethodChannel channel, Handler handler) {
        super(false);
        this.channel = channel;
        this.handler = handler;
    }

    @Override
    public long open(DataSpec spec) throws IOException {
        transferInitializing(spec);
        reader = UUID.randomUUID().toString();
        try {
            Object result = request("open", AudioPlayer.mapOf(
                    "source", spec.uri.getLastPathSegment(), "reader", reader,
                    "start", spec.position, "end", spec.length == C.LENGTH_UNSET ? null : spec.position + spec.length));
            if (!(result instanceof Map<?, ?> info)
                    || !Long.valueOf(spec.position).equals(AudioPlayer.getLong(info.get("offset")))) {
                throw new IOException("Unexpected cache range");
            }
            Long total = AudioPlayer.getLong(info.get("length"));
            Long count = AudioPlayer.getLong(info.get("count"));
            if (total != null && spec.position > total) {
                throw new IOException("Cache position beyond end of source");
            }
            // A partial response may cover less than the requested range.
            long available = total == null ? spec.length : total - spec.position;
            if (spec.length != C.LENGTH_UNSET) available = Math.min(available, spec.length);
            if (count != null && (count < 0 || (available != C.LENGTH_UNSET && count > available))) {
                throw new IOException("Unexpected cache byte count");
            }
            remaining = count == null ? available : count;
            contentType = (String)info.get("type");
            uri = spec.uri;
            transferStarted(spec);
            return spec.length == C.LENGTH_UNSET ? remaining : spec.length;
        } catch (IOException | RuntimeException error) {
            close();
            throw error;
        }
    }

    @Override
    public int read(byte[] buffer, int offset, int length) throws IOException {
        if (length == 0) return 0;
        if (remaining == 0) return C.RESULT_END_OF_INPUT;
        if (chunk == null || !chunk.hasRemaining()) {
            Object result = request("read", reader);
            if (result == null) {
                if (remaining > 0) throw new EOFException("Incomplete cache range");
                remaining = 0;
                return C.RESULT_END_OF_INPUT;
            }
            if (!(result instanceof byte[] data) || data.length == 0
                    || (remaining != C.LENGTH_UNSET && data.length > remaining)) {
                throw new IOException("Invalid cache data");
            }
            chunk = ByteBuffer.wrap(data);
        }
        int copied = Math.min(length, chunk.remaining());
        chunk.get(buffer, offset, copied);
        if (remaining != C.LENGTH_UNSET) remaining -= copied;
        bytesTransferred(copied);
        return copied;
    }

    @Override
    public Uri getUri() {
        return uri;
    }

    @Override
    public Map<String, List<String>> getResponseHeaders() {
        return contentType == null ? Collections.emptyMap()
                : Collections.singletonMap("Content-Type", Collections.singletonList(contentType));
    }

    @Override
    public void close() {
        if (reader != null) {
            post("close", reader, null);
            reader = null;
        }
        if (uri != null) {
            uri = null;
            contentType = null;
            chunk = null;
            transferEnded();
        }
    }

    // Only the loader waits. Media3 interrupts it on seek, stop or release.
    private Object request(String method, Object arguments) throws IOException {
        if (Looper.myLooper() == handler.getLooper()) {
            throw new IOException("Cannot wait for cache data on the platform thread");
        }
        Reply reply = new Reply();
        post(method, arguments, reply);
        try {
            reply.ready.await();
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
            close();
            throw new InterruptedIOException("Cache read cancelled");
        }
        if (reply.error != null) throw reply.error;
        return reply.value;
    }

    private void post(String method, Object arguments, Reply reply) {
        boolean posted = handler.post(() -> {
            try {
                channel.invokeMethod(method, arguments, reply);
            } catch (RuntimeException error) {
                if (reply != null) reply.error(method, error.getMessage(), null);
                else Log.w(AudioPlayer.TAG, "Could not close the cache reader", error);
            }
        });
        if (!posted && reply != null) reply.error(method, "Platform thread stopped", null);
    }

    private static final class Reply implements MethodChannel.Result {
        final CountDownLatch ready = new CountDownLatch(1);
        Object value;
        IOException error;

        @Override
        public void success(Object result) {
            value = result;
            ready.countDown();
        }

        @Override
        public void error(String code, String message, Object details) {
            error = new IOException(code + ": " + message);
            ready.countDown();
        }

        @Override
        public void notImplemented() {
            error("cache", "Cache reader unavailable", null);
        }
    }
}
