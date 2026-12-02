package com.ryanheise.just_audio;

import android.content.Context;
import androidx.annotation.Nullable;
import androidx.media3.common.C;
import androidx.media3.common.Format;
import androidx.media3.common.MimeTypes;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.common.util.Util;
import androidx.media3.exoplayer.DefaultRenderersFactory;
import androidx.media3.exoplayer.audio.AudioSink;
import androidx.media3.exoplayer.audio.ForwardingAudioSink;
import java.nio.ByteBuffer;
import java.util.HashMap;
import java.util.Map;

@UnstableApi
final class PlaybackPcmCapture extends DefaultRenderersFactory {
    private final PcmHistory history = new PcmHistory();

    PlaybackPcmCapture(Context context) {
        super(context);
    }

    @Override
    @Nullable
    protected AudioSink buildAudioSink(
            Context context, boolean enableFloatOutput, boolean enableAudioTrackPlaybackParams) {
        AudioSink sink = super.buildAudioSink(context, enableFloatOutput, enableAudioTrackPlaybackParams);
        return sink == null ? null : new PcmSink(sink, history);
    }

    @Nullable
    Map<String, Object> readWindow() {
        return history.readWindow();
    }

    private static final class PcmSink extends ForwardingAudioSink {
        private final PcmHistory history;
        @Nullable private ByteBuffer pendingBuffer;
        private int bufferStart;

        PcmSink(AudioSink sink, PcmHistory history) {
            super(sink);
            this.history = history;
        }

        @Override
        public void configure(Format format, int specifiedBufferSize, @Nullable int[] outputChannels)
                throws ConfigurationException {
            super.configure(format, specifiedBufferSize, outputChannels);
            pendingBuffer = null;
            history.configure(format);
        }

        @Override
        public boolean handleBuffer(ByteBuffer buffer, long presentationTimeUs, int encodedAccessUnitCount)
                throws InitializationException, WriteException {
            if (buffer != pendingBuffer) {
                pendingBuffer = buffer;
                bufferStart = buffer.position();
            }
            int before = buffer.position();
            boolean consumed = super.handleBuffer(buffer, presentationTimeUs, encodedAccessUnitCount);
            if (buffer.position() > before) {
                // Media3 retries partial writes with the same buffer, position and timestamp.
                // Count each complete frame once and leave the original bytes untouched.
                history.append(buffer, bufferStart, before, buffer.position(), presentationTimeUs);
            }
            if (consumed) pendingBuffer = null;
            return consumed;
        }

        @Override
        public long getCurrentPositionUs(boolean sourceEnded) {
            long positionUs = super.getCurrentPositionUs(sourceEnded);
            history.setPositionUs(positionUs);
            return positionUs;
        }

        @Override
        public void flush() {
            super.flush();
            clearCapture();
        }

        @Override
        public void reset() {
            super.reset();
            clearCapture();
        }

        @Override
        public void release() {
            super.release();
            pendingBuffer = null;
            history.release();
        }

        private void clearCapture() {
            pendingBuffer = null;
            history.clear();
        }
    }

    // The renderer writes and updates the playout clock on its playback thread.
    // The Flutter method channel copies out a window on the application thread.
    private static final class PcmHistory {
        private static final int WINDOW_FRAMES = 2048;
        private static final int HISTORY_SECONDS = 3;
        private static final int MAX_HISTORY_RATE = 192_000;

        private float[] frames = new float[0];
        private int sampleRate;
        private int channels;
        private int encoding;
        private int frameBytes;
        private int sampleBytes;
        private int frameCount;
        private long endFrame;
        private long positionUs = AudioSink.CURRENT_POSITION_NOT_SET;

        synchronized void configure(Format format) {
            clear();
            sampleRate = format.sampleRate;
            channels = format.channelCount;
            encoding = format.pcmEncoding;
            frameBytes = MimeTypes.AUDIO_RAW.equals(format.sampleMimeType)
                    && sampleRate > 0 && channels > 0 && Util.isEncodingLinearPcm(encoding)
                    ? Util.getPcmFrameSize(encoding, channels) : 0;
            sampleBytes = frameBytes == 0 ? 0 : frameBytes / channels;
            if (frameBytes > 0) {
                int capacity = Math.max(WINDOW_FRAMES, Math.min(sampleRate, MAX_HISTORY_RATE) * HISTORY_SECONDS);
                if (frames.length != capacity) frames = new float[capacity];
            }
        }

        synchronized void clear() {
            frameCount = 0;
            positionUs = AudioSink.CURRENT_POSITION_NOT_SET;
        }

        synchronized void release() {
            clear();
            frames = new float[0];
            frameBytes = 0;
        }

        synchronized void setPositionUs(long value) {
            positionUs = value;
        }

        synchronized void append(ByteBuffer buffer, int start, int before, int after, long presentationTimeUs) {
            if (frameBytes == 0) return;
            int firstFrame = (before - start) / frameBytes;
            int nextFrame = (after - start) / frameBytes;
            if (firstFrame >= nextFrame) return;

            long startFrame = toFrame(presentationTimeUs) + firstFrame;
            if (frameCount > 0) {
                // Packet timestamps can be rounded to milliseconds.
                if (Math.abs(startFrame - endFrame) <= timestampToleranceFrames()) {
                    startFrame = endFrame;
                } else {
                    frameCount = 0;
                }
            }
            for (int frame = firstFrame; frame < nextFrame; frame++) {
                int offset = start + frame * frameBytes;
                float sum = 0;
                for (int channel = 0; channel < channels; channel++) {
                    sum += readSample(buffer, offset + channel * sampleBytes);
                }
                frames[index(startFrame + frame - firstFrame)] = sum / channels;
            }
            int appended = nextFrame - firstFrame;
            endFrame = startFrame + appended;
            frameCount = Math.min(frames.length, frameCount + appended);
        }

        @Nullable
        synchronized Map<String, Object> readWindow() {
            if (frameCount == 0 || positionUs == AudioSink.CURRENT_POSITION_NOT_SET) return null;
            long playbackFrame = toFrame(positionUs);
            if (playbackFrame > endFrame + timestampToleranceFrames()) return null;
            long end = Math.min(playbackFrame, endFrame);
            int count = (int) Math.min(WINDOW_FRAMES, Math.max(0, end - (endFrame - frameCount)));
            if (count == 0) return null;

            float[] window = new float[count];
            int start = index(end - count);
            int head = Math.min(count, frames.length - start);
            System.arraycopy(frames, start, window, 0, head);
            System.arraycopy(frames, 0, window, head, count - head);
            Map<String, Object> result = new HashMap<>();
            result.put("samples", window);
            result.put("sampleRate", sampleRate);
            return result;
        }

        private long toFrame(long timeUs) {
            return Math.round(timeUs * (sampleRate / 1_000_000.0));
        }

        private int timestampToleranceFrames() {
            return Math.max(1, sampleRate / 1000);
        }

        private int index(long frame) {
            int slot = (int) (frame % frames.length);
            return slot < 0 ? slot + frames.length : slot;
        }

        // The PCM buffers handed to DefaultAudioSink use little-endian byte order.
        private float readSample(ByteBuffer buffer, int offset) {
            switch (encoding) {
                case C.ENCODING_PCM_8BIT:
                    return ((buffer.get(offset) & 0xff) - 128) / 128f;
                case C.ENCODING_PCM_16BIT:
                    return buffer.getShort(offset) / 32_768f;
                case C.ENCODING_PCM_16BIT_BIG_ENDIAN:
                    return Short.reverseBytes(buffer.getShort(offset)) / 32_768f;
                case C.ENCODING_PCM_24BIT:
                    return read24Bit(buffer, offset, offset + 2);
                case C.ENCODING_PCM_24BIT_BIG_ENDIAN:
                    return read24Bit(buffer, offset + 2, offset);
                case C.ENCODING_PCM_32BIT:
                    return buffer.getInt(offset) / 2_147_483_648f;
                case C.ENCODING_PCM_32BIT_BIG_ENDIAN:
                    return Integer.reverseBytes(buffer.getInt(offset)) / 2_147_483_648f;
                case C.ENCODING_PCM_FLOAT:
                    float sample = buffer.getFloat(offset);
                    return Float.isFinite(sample) ? Math.max(-1f, Math.min(sample, 1f)) : 0;
                default:
                    return 0;
            }
        }

        private static float read24Bit(ByteBuffer buffer, int low, int high) {
            int middle = (low + high) / 2;
            int value = (buffer.get(high) << 16)
                    | ((buffer.get(middle) & 0xff) << 8) | (buffer.get(low) & 0xff);
            return value / 8_388_608f;
        }
    }
}
