"""Zero-phase FFT band convolution and frame spectra on Metal (MLX), float32.

A 30 s stereo block's band convolution is ~0.12 s with numpy's CPU FFT and ~5 ms on the GPU
(``mlx.core.fft``); the de-esser and the de-robotizer call it once per 30 s block in two passes.
Both round their output to 16-bit PCM, where the float32 difference (~4e-7) is below one LSB.
"""

from __future__ import annotations

import importlib

import numpy as np
import numpy.typing as npt

Floats = npt.NDArray[np.float64]
Window = npt.NDArray[np.float32] | npt.NDArray[np.float64]
mx = importlib.import_module("mlx.core")


def convolve(channels: Floats, taps: Floats) -> Floats:
    """``channels`` (samples x channels) convolved with zero-phase ``taps``, same length."""
    size = 1 << (len(channels) + len(taps) - 2).bit_length()
    spectrum = (
        mx.fft.rfft(mx.array(np.asarray(channels, np.float32)), n=size, axis=0)
        * mx.fft.rfft(mx.array(np.asarray(taps, np.float32)), n=size)[:, None]
    )
    full = mx.fft.irfft(spectrum, n=size, axis=0)
    half = len(taps) // 2
    return np.asarray(full[half : half + len(channels)], dtype=np.float64)


def frame_power(frames: Floats | npt.NDArray[np.float32], window: Window, size: int) -> Floats:
    """Power spectrum of each windowed frame: ``|rfft(frames * window, n=size)| ** 2``."""
    windowed = mx.array(np.asarray(frames, np.float32)) * mx.array(np.asarray(window, np.float32))
    return np.asarray(mx.abs(mx.fft.rfft(windowed, n=size, axis=1)) ** 2, dtype=np.float64)


def autocorrelation(frames: Floats | npt.NDArray[np.float32], window: Window, size: int) -> Floats:
    """Each windowed frame's autocorrelation over its first ``size`` lags (``irfft`` of the
    zero-padded power spectrum at ``2 * size``)."""
    windowed = mx.array(np.asarray(frames, np.float32)) * mx.array(np.asarray(window, np.float32))
    padded = mx.fft.rfft(windowed, n=2 * size, axis=1)
    ac = mx.fft.irfft(mx.abs(padded) ** 2, n=2 * size, axis=1)
    return np.asarray(ac, dtype=np.float64)[:, :size]
