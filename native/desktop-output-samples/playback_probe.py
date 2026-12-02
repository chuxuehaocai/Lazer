"""Exercise the capture ABI with libmpv playback in two sibling processes.

Run with the capture library path and libmpv path (or its Linux soname).
Use --ao pulse to select PulseAudio explicitly when testing its server.
"""

import argparse
import array
import ctypes
import math
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import wave


def write_tone(path, hz, rate):
    # Write a one-second loop with an integer number of cycles.
    pcm = array.array('h', (round(8192 * math.sin(math.tau * hz * i / rate)) for i in range(rate)))
    if sys.byteorder != 'little':
        pcm.byteswap()
    with wave.open(str(path), 'wb') as output:
        output.setparams((1, 2, rate, rate, 'NONE', 'PCM'))
        output.writeframes(pcm.tobytes())


def bind(dll, name, result, *args):
    function = getattr(dll, name)
    function.restype = result
    function.argtypes = args
    return function


def mpv_player(library, clip, driver):
    mpv = ctypes.CDLL(library)
    pointer = ctypes.c_void_p
    string = ctypes.c_char_p
    handle = bind(mpv, 'mpv_create', pointer)()
    if not handle:
        raise RuntimeError('mpv_create failed')
    set_option = bind(mpv, 'mpv_set_option_string', ctypes.c_int, pointer, string, string)
    options = {'video': 'no', 'volume': '35', 'loop-file': 'inf'}
    if driver:
        options['ao'] = driver
    for name, value in options.items():
        if set_option(handle, name.encode(), value.encode()) < 0:
            raise RuntimeError(f'mpv could not set {name}={value}')
    if bind(mpv, 'mpv_initialize', ctypes.c_int, pointer)(handle) < 0:
        raise RuntimeError('mpv_initialize failed')
    command = bind(mpv, 'mpv_command', ctypes.c_int, pointer, ctypes.POINTER(string))
    argv = (string * 3)(b'loadfile', str(clip).encode(), None)
    if command(handle, argv) < 0:
        raise RuntimeError(f'mpv could not play {clip}')
    destroy = bind(mpv, 'mpv_terminate_destroy', None, pointer)
    return lambda: destroy(handle)


def magnitude(pcm, count, rate, hz):
    phase = math.tau * hz / rate
    real = sum(pcm[i] * math.cos(i * phase) for i in range(count))
    imaginary = sum(pcm[i] * math.sin(i * phase) for i in range(count))
    return 2 * math.hypot(real, imaginary) / count


def verify_capture(args, root, hz, outside_hz):
    capture = ctypes.CDLL(args.capture)
    pointer = ctypes.c_void_p
    if bind(capture, 'lazer_output_samples_abi_version', ctypes.c_uint32)() != 1:
        raise RuntimeError('unexpected capture ABI')
    rate = bind(capture, 'lazer_output_samples_rate', ctypes.c_uint32)()
    if rate != 48000:
        raise RuntimeError(f'unexpected capture rate {rate}')
    handle = bind(capture, 'lazer_output_samples_create', pointer)()
    if not handle:
        raise RuntimeError('process capture is unavailable')
    read = bind(capture, 'lazer_output_samples_read', ctypes.c_int32, pointer,
                ctypes.POINTER(ctypes.c_float), ctypes.c_int32)
    destroy = bind(capture, 'lazer_output_samples_destroy', None, pointer)
    pcm = (ctypes.c_float * 2048)()
    close_player = mpv_player(args.mpv, root / f'{hz}.wav', args.ao)
    ready = root / f'{hz}.ready'
    other_ready = root / f'{outside_hz}.ready'
    done = root / f'{hz}.done'
    other_done = root / f'{outside_hz}.done'
    checked = 0
    deadline = time.monotonic() + args.timeout
    count = 0
    own_peak = 0.0
    try:
        while time.monotonic() < deadline:
            count = read(handle, pcm, len(pcm))
            # A backend can publish a short fragment while the ring is
            # warming up or after a discontinuity under load.
            if count >= 512:
                own_peak = magnitude(pcm, count, rate, hz)
                if own_peak > .002:
                    if not ready.exists():
                        ready.touch()
                    if other_ready.exists():
                        outside_peak = magnitude(pcm, count, rate, outside_hz)
                        if outside_peak >= own_peak / 5:
                            raise RuntimeError(f'{hz} Hz level {own_peak:.5f}, other process leaked {outside_peak:.5f}')
                        checked += 1
                        if checked == 4:
                            print(f'{hz} Hz: {count} frames at {rate} Hz, own peak {own_peak:.5f}, '
                                  f'other-process peak {outside_peak:.5f}', flush=True)
                            done.touch()
                        if done.exists() and other_done.exists():
                            return
            time.sleep(.03)
        raise RuntimeError(f'could not verify {hz} Hz playback ({count} frames, peak {own_peak:.5f})')
    finally:
        destroy(handle)
        close_player()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('capture')
    parser.add_argument('mpv')
    parser.add_argument('--ao')
    parser.add_argument('--timeout', type=int, default=12,
                        help='seconds to wait for playback samples in each worker')
    parser.add_argument('--worker', nargs=3, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.worker:
        root, hz, outside_hz = args.worker
        verify_capture(args, Path(root), int(hz), int(outside_hz))
        return

    with tempfile.TemporaryDirectory(prefix='lazer-pcm-') as folder:
        root = Path(folder)
        first, second = 719, 2137
        write_tone(root / f'{first}.wav', first, 44100)
        write_tone(root / f'{second}.wav', second, 48000)
        command = [sys.executable, __file__, args.capture, args.mpv, '--timeout', str(args.timeout)]
        if args.ao:
            command += ['--ao', args.ao]
        workers = []
        try:
            for own, other in [(first, second), (second, first)]:
                workers.append(subprocess.Popen(command + ['--worker', folder, str(own), str(other)]))
            if any(worker.wait(timeout=args.timeout + 20) != 0 for worker in workers):
                raise RuntimeError('desktop PCM playback isolation check failed')
        finally:
            for worker in workers:
                if worker.poll() is None:
                    worker.kill()
                    worker.wait()


if __name__ == '__main__':
    main()
