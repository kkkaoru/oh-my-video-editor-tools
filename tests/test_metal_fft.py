"""The Metal FFT helpers agree with numpy's FFT to float32 precision."""

import numpy as np

from replay import metal_fft


def test_convolve_matches_numpy_fft() -> None:
    rng = np.random.default_rng(0)
    channels = rng.standard_normal((5000, 2))
    taps = np.hanning(255) * np.sinc(np.linspace(-2, 2, 255))
    size = 1 << (len(channels) + len(taps) - 2).bit_length()
    spectrum = np.fft.rfft(channels, n=size, axis=0) * np.fft.rfft(taps, n=size)[:, None]
    full = np.fft.irfft(spectrum, n=size, axis=0)
    expected = full[len(taps) // 2 : len(taps) // 2 + len(channels)]
    assert np.allclose(metal_fft.convolve(channels, taps), expected, atol=1e-4)


def test_frame_power_and_autocorrelation_match_numpy_fft() -> None:
    rng = np.random.default_rng(1)
    frames = rng.standard_normal((40, 256)).astype(np.float32)
    window = np.hanning(256).astype(np.float32)
    power = metal_fft.frame_power(frames.astype(np.float64), window, 256)
    expected_power = np.abs(np.fft.rfft(frames * window, axis=1)) ** 2
    assert np.allclose(power, expected_power, rtol=1e-4, atol=1e-4)
    ac = metal_fft.autocorrelation(frames.astype(np.float64), window, 256)
    padded = np.fft.rfft(frames * window, n=512, axis=1)
    expected_ac = np.fft.irfft(np.abs(padded) ** 2, n=512, axis=1)[:, :256]
    assert np.allclose(ac, expected_ac, rtol=1e-4, atol=1e-4)
