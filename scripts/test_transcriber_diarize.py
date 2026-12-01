"""Worker regression tests. No inference models or sherpa-onnx install are needed."""

import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from unittest.mock import Mock

import numpy as np
import soundfile as sf

import transcriber_diarize as worker


def segment(start, end, speaker):
    return SimpleNamespace(start=start, end=end, speaker=speaker)


class OutputTests(unittest.TestCase):
    def test_sorts_segments_and_assigns_identities_by_first_appearance(self):
        result = worker.normalize_segments([
            segment(4, 5, 7), segment(0, 2, 42), segment(1, 3, 7), segment(6, 7, 42),
        ], 7)
        self.assertEqual(result, {"version": 1, "segments": [
            {"start": 0, "end": 2, "speaker": "Speaker 1"},
            {"start": 1, "end": 3, "speaker": "Speaker 2"},
            {"start": 4, "end": 5, "speaker": "Speaker 2"},
            {"start": 6, "end": 7, "speaker": "Speaker 1"},
        ]})

    def test_rejects_invalid_model_output(self):
        invalid = [segment(-1, 1, 0), segment(0, float("nan"), 0), segment(float("inf"), 1, 0),
                   segment(1, 1, 0), segment(2, 1, 0), segment(0, 8, 0), segment(0, 1, -1),
                   segment(0, 1, 1.5), segment(0, 1, True), segment(True, 2, 0)]
        for value in invalid:
            with self.subTest(value=value), self.assertRaises(ValueError):
                worker.normalize_segments([value], 7)

    def test_handles_silence_and_roundoff_at_audio_end(self):
        self.assertEqual(worker.normalize_segments([], 2), {"version": 1, "segments": []})
        self.assertEqual(worker.normalize_segments([segment(1, 2.00001, 0)], 2)["segments"][0]["end"], 2)

    def test_limits_result_size(self):
        with patch.object(worker, "MAX_SEGMENTS", 1), self.assertRaises(ValueError):
            worker.normalize_segments([segment(0, 1, 0), segment(1, 2, 0)], 2)

    def test_writes_complete_json_atomically_without_temporary_files(self):
        with tempfile.TemporaryDirectory() as folder:
            output = Path(folder) / "speakers.json"
            output.write_text("old", encoding="utf-8")
            result = worker.normalize_segments([segment(0, 1, 0)], 1)
            worker.write_result(output, result)
            self.assertEqual(json.loads(output.read_text(encoding="utf-8")), result)
            self.assertEqual(list(Path(folder).iterdir()), [output])


class AudioTests(unittest.TestCase):
    def test_chunked_stereo_downmix_and_resampling_keep_timeline_alignment(self):
        # A tiny block forces interpolation across boundaries as well as within each block.
        stereo = np.column_stack((np.linspace(-0.9, 0.9, 31), np.linspace(-0.3, 0.3, 31))).astype(np.float32)
        with tempfile.TemporaryDirectory() as folder:
            audio = Path(folder) / "stereo.wav"
            sf.write(str(audio), stereo, 12_000, subtype="FLOAT")
            with patch.object(worker, "BLOCK_FRAMES", 3):
                actual, duration = worker.read_soundfile(audio, 16_000, np, sf)
        count = round(len(stereo) * 16_000 / 12_000)
        expected = np.interp(np.arange(count) * 12_000 / 16_000,
                             np.arange(len(stereo)), stereo.mean(axis=1))
        np.testing.assert_allclose(actual, expected, atol=1e-7)
        self.assertEqual(actual.dtype, np.float32)
        self.assertAlmostEqual(duration, len(stereo) / 12_000)
        self.assertLessEqual(abs(len(actual) / 16_000 - duration), 1 / 16_000)

    def test_downsamples_without_changing_audio_duration(self):
        mono = np.linspace(-1, 1, 120, dtype=np.float32)
        with tempfile.TemporaryDirectory() as folder:
            audio = Path(folder) / "mono.wav"
            sf.write(str(audio), mono, 48_000, subtype="FLOAT")
            with patch.object(worker, "BLOCK_FRAMES", 11):
                actual, duration = worker.read_soundfile(audio, 16_000, np, sf)
        np.testing.assert_allclose(actual, mono[::3], atol=1e-7)
        self.assertEqual(duration, 120 / 48_000)

    def test_rejects_empty_audio_nonfinite_samples_and_duration_over_limit(self):
        for frames, source_rate, target_rate in [(0, 16_000, 16_000), (1, 0, 16_000),
                                                 (7201 * 16_000, 16_000, 16_000)]:
            with self.subTest(frames=frames), self.assertRaises(ValueError):
                worker.sample_count(frames, source_rate, target_rate)
        with tempfile.TemporaryDirectory() as folder:
            audio = Path(folder) / "nonfinite.wav"
            sf.write(str(audio), np.array([0, np.nan, 0], dtype=np.float32), 16_000, subtype="FLOAT")
            with self.assertRaisesRegex(ValueError, "non-finite"):
                worker.read_soundfile(audio, 16_000, np, sf)

    def test_reports_missing_ffmpeg_without_starting_a_shell(self):
        with patch.object(worker.shutil, "which", return_value=None), self.assertRaisesRegex(ValueError, "needs ffmpeg"):
            worker.convert_with_ffmpeg(Path("voice memo.m4a"), 16_000, Path("unused"))

    def test_ffmpeg_receives_audio_filename_as_a_single_argument(self):
        process = SimpleNamespace(poll=lambda: 0, wait=lambda: 0, returncode=0)
        with tempfile.TemporaryDirectory() as folder, patch.object(worker.shutil, "which", return_value="/bin/ffmpeg"), \
                patch.object(worker.subprocess, "Popen", return_value=process) as start:
            audio = Path(folder) / "voice memo;$(echo test).m4a"
            worker.convert_with_ffmpeg(audio, 16_000, folder)
            args, kwargs = start.call_args
            self.assertEqual(args[0][args[0].index("-i") + 1], str(audio))
            self.assertNotIn("shell", kwargs)
            self.assertEqual(kwargs["stdin"], worker.subprocess.DEVNULL)

    def test_native_termination_kills_the_active_decoder(self):
        process = Mock()
        process.poll.return_value = None
        with patch.object(worker, "_active_decoder", process), self.assertRaises(SystemExit) as cancelled:
            worker.terminate_worker(15, None)
        process.kill.assert_called_once()
        self.assertEqual(cancelled.exception.code, 143)

    def test_decoder_timeout_kills_and_reaps_the_process(self):
        process = Mock()
        process.poll.return_value = None
        with tempfile.TemporaryDirectory() as folder, \
                patch.object(worker.shutil, "which", return_value="/bin/ffmpeg"), \
                patch.object(worker.subprocess, "Popen", return_value=process), \
                patch.object(worker, "FFMPEG_TIMEOUT_SECONDS", -1), \
                self.assertRaisesRegex(ValueError, "timed out"):
            worker.convert_with_ffmpeg(Path("audio.m4a"), 16_000, folder)
        process.kill.assert_called_once()
        process.wait.assert_called_once()
        self.assertIsNone(worker._active_decoder)


class ConfigurationTests(unittest.TestCase):
    def test_model_folder_validation_and_input_overwrite_protection(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            audio = root / "audio.wav"
            audio.write_bytes(b"audio")
            with self.assertRaisesRegex(ValueError, "segmentation.onnx"):
                worker.validate_paths(audio, root, root / "out.json", 0)
            for name in ("segmentation.onnx", "embedding.onnx"):
                (root / name).write_bytes(b"model")
            worker.validate_paths(audio, root, root / "out.json", 0)
            for output in (audio, root / "segmentation.onnx", root / "embedding.onnx"):
                with self.subTest(output=output), self.assertRaises(ValueError):
                    worker.validate_paths(audio, root, output, 0)
            for speakers in (-1, 33, True):
                with self.subTest(speakers=speakers), self.assertRaises(ValueError):
                    worker.validate_paths(audio, root, root / "out.json", speakers)

    def test_automatic_and_fixed_counts_use_cpu_with_two_threads(self):
        fake = SimpleNamespace(
            OfflineSpeakerDiarizationConfig=lambda **kwargs: SimpleNamespace(**kwargs, validate=lambda: True),
            OfflineSpeakerSegmentationModelConfig=lambda **kwargs: SimpleNamespace(**kwargs),
            OfflineSpeakerSegmentationPyannoteModelConfig=lambda **kwargs: SimpleNamespace(**kwargs),
            SpeakerEmbeddingExtractorConfig=lambda **kwargs: SimpleNamespace(**kwargs),
            FastClusteringConfig=lambda **kwargs: SimpleNamespace(**kwargs),
            OfflineSpeakerDiarization=lambda config: config,
        )
        for count, expected in ((0, -1), (3, 3)):
            config = worker.create_diarizer(fake, Path("models"), count)
            self.assertEqual(config.clustering.num_clusters, expected)
            self.assertEqual(config.segmentation.provider, "cpu")
            self.assertEqual(config.embedding.provider, "cpu")
            self.assertEqual(config.segmentation.num_threads, 2)
            self.assertEqual(config.embedding.num_threads, 2)


if __name__ == "__main__":
    unittest.main()
