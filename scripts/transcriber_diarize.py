#!/usr/bin/env python3
"""Offline speaker diarization using locally supplied sherpa-onnx models.

Install requirements-diarization.txt and put a sherpa pyannote segmentation
model at segmentation.onnx and a 3dspeaker embedding model at embedding.onnx.
This worker never fetches models or sends audio over the network.
"""

import argparse
import importlib
import json
import math
import numbers
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time


MAX_AUDIO_SECONDS = 2 * 60 * 60
MAX_OUTPUT_SAMPLES = 115_200_000  # 2 hours of 16 kHz float32 audio (about 440 MiB).
MAX_SEGMENTS = 100_000
FFMPEG_TIMEOUT_SECONDS = 15 * 60
BLOCK_FRAMES = 65_536
_active_decoder = None


def terminate_worker(signum, _frame):
    """Native cancellation must also terminate a decoder started by this worker."""
    if _active_decoder is not None and _active_decoder.poll() is None:
        try:
            _active_decoder.kill()
        except OSError:
            pass  # The child may have exited between poll and kill.
    raise SystemExit(128 + signum)


def validate_paths(audio, model_dir, output, speakers):
    audio, model_dir, output = (Path(value).expanduser().resolve() for value in (audio, model_dir, output))
    if not audio.is_file():
        raise ValueError("The audio file does not exist.")
    if not model_dir.is_dir():
        raise ValueError("The speaker model folder does not exist.")
    models = [model_dir / "segmentation.onnx", model_dir / "embedding.onnx"]
    for model in models:
        if not model.is_file() or model.stat().st_size == 0:
            raise ValueError(f"Missing local speaker model: {model.name}")
    if output == audio or output in models:
        raise ValueError("The output must not overwrite audio or model files.")
    if not output.parent.is_dir() or output.is_dir():
        raise ValueError("The output folder does not exist or the output is a folder.")
    if isinstance(speakers, bool) or not isinstance(speakers, int) or not 0 <= speakers <= 32:
        raise ValueError("The number of speakers must be 0 (automatic) through 32.")
    return audio, model_dir, output


def create_diarizer(sherpa, model_dir, speakers):
    config = sherpa.OfflineSpeakerDiarizationConfig(
        segmentation=sherpa.OfflineSpeakerSegmentationModelConfig(
            pyannote=sherpa.OfflineSpeakerSegmentationPyannoteModelConfig(
                model=str(model_dir / "segmentation.onnx"), window_shift_ratio=0.1,
            ),
            num_threads=2, provider="cpu", debug=False,
        ),
        embedding=sherpa.SpeakerEmbeddingExtractorConfig(
            model=str(model_dir / "embedding.onnx"), num_threads=2, provider="cpu", debug=False,
        ),
        clustering=sherpa.FastClusteringConfig(num_clusters=speakers if speakers else -1, threshold=0.5),
        min_duration_on=0.3, min_duration_off=0.5,
    )
    if not config.validate():
        raise ValueError("The local speaker models are not a valid sherpa-onnx diarization configuration.")
    return sherpa.OfflineSpeakerDiarization(config)


def sample_count(frames, source_rate, target_rate):
    if not 1 <= frames or not 1 <= source_rate <= 384_000 or not 8_000 <= target_rate <= 96_000:
        raise ValueError("The audio is empty or has an unsupported sample rate.")
    if frames / source_rate > MAX_AUDIO_SECONDS:
        raise ValueError("Speaker labels currently support recordings up to two hours.")
    count = max(1, round(frames * target_rate / source_rate))
    if count > MAX_OUTPUT_SAMPLES:
        raise ValueError("This recording exceeds the speaker worker's audio memory limit.")
    return count


def read_soundfile(audio, target_rate, np, sf):
    """Downmix and resample in blocks, retaining interpolation across block boundaries."""
    with sf.SoundFile(str(audio)) as source:
        if not 1 <= source.channels <= 32:
            raise ValueError("The audio must contain between 1 and 32 channels.")
        count = sample_count(source.frames, source.samplerate, target_rate)
        duration = source.frames / source.samplerate
        samples = np.empty(count, dtype=np.float32)
        written, offset, previous = 0, 0, None
        ratio = source.samplerate / target_rate
        for block in source.blocks(blocksize=BLOCK_FRAMES, dtype="float32", always_2d=True):
            if not np.isfinite(block).all():
                raise ValueError("The audio contains non-finite samples.")
            mono = block.mean(axis=1, dtype=np.float32)
            stop = offset + len(mono)
            end = min(count, math.floor((stop - 1) / ratio) + 1)
            if previous is not None:
                mono = np.concatenate((previous, mono))
                start = offset - 1
            else:
                start = offset
            if end > written:
                locations = np.arange(written, end, dtype=np.float64) * ratio
                samples[written:end] = np.interp(locations, np.arange(start, stop), mono)
                written = end
            previous = mono[-1:]
            offset = stop
        if offset != source.frames or previous is None:
            raise ValueError("The audio file ended before its declared duration.")
        samples[written:] = previous[0]
        return samples, duration


def convert_with_ffmpeg(audio, target_rate, folder):
    global _active_decoder
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        raise ValueError("This audio format needs ffmpeg. Install ffmpeg or use a WAV, FLAC or OGG file.")
    converted = Path(folder) / "audio.wav"
    error_log = Path(folder) / "ffmpeg-error.txt"
    command = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-i", str(audio),
               "-vn", "-ac", "1", "-ar", str(target_rate), "-t", str(MAX_AUDIO_SECONDS + 1),
               "-c:a", "pcm_f32le", "-y", str(converted)]
    size_limit = MAX_OUTPUT_SAMPLES * 4 + 65_536
    with error_log.open("wb") as errors:
        process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=errors,
                                   creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        try:
            _active_decoder = process
            deadline = time.monotonic() + FFMPEG_TIMEOUT_SECONDS
            while process.poll() is None:
                if time.monotonic() >= deadline:
                    raise ValueError("Audio conversion timed out.")
                if converted.exists() and converted.stat().st_size > size_limit:
                    raise ValueError("The converted audio exceeds the speaker worker's memory limit.")
                if error_log.stat().st_size > 65_536:
                    raise ValueError("Audio conversion failed with excessive diagnostic output.")
                try:
                    process.wait(timeout=0.2)
                except subprocess.TimeoutExpired:
                    pass
        finally:
            if process.poll() is None:
                process.kill()
            process.wait()
            _active_decoder = None
    if process.returncode != 0:
        with error_log.open("rb") as errors:
            detail = errors.read(2048).decode("utf-8", errors="replace").strip()
        raise ValueError(f"ffmpeg could not decode the audio: {detail or 'unknown decoding error'}")
    return converted


def load_audio(audio, target_rate, np, sf):
    try:
        return read_soundfile(audio, target_rate, np, sf)
    except sf.LibsndfileError:
        with tempfile.TemporaryDirectory(prefix="transcriber-speakers-") as folder:
            return read_soundfile(convert_with_ffmpeg(audio, target_rate, folder), target_rate, np, sf)


def normalize_segments(raw_segments, duration):
    if not math.isfinite(duration) or duration <= 0:
        raise ValueError("The audio duration is invalid.")
    validated = []
    for raw in raw_segments:
        if len(validated) >= MAX_SEGMENTS:
            raise ValueError("The speaker model returned too many segments.")
        start, end, speaker = raw.start, raw.end, raw.speaker
        if isinstance(start, bool) or isinstance(end, bool):
            raise ValueError("The speaker model returned invalid timestamps.")
        start, end = float(start), float(end)
        if not math.isfinite(start) or not math.isfinite(end) or start < 0 or end <= start or end > duration + 0.1:
            raise ValueError("The speaker model returned timestamps outside the recording.")
        if isinstance(speaker, bool) or not isinstance(speaker, numbers.Integral) or speaker < 0:
            raise ValueError("The speaker model returned an invalid speaker identity.")
        validated.append((start, min(end, duration), int(speaker)))
    validated.sort(key=lambda segment: (segment[0], segment[1], segment[2]))
    identities, segments = {}, []
    for start, end, speaker in validated:
        if end <= start:
            raise ValueError("The speaker model returned an empty segment.")
        if speaker not in identities:
            identities[speaker] = f"Speaker {len(identities) + 1}"
        segments.append({"start": start, "end": end, "speaker": identities[speaker]})
    return {"version": 1, "segments": segments}


def write_result(output, result):
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=output.parent,
                                         prefix=output.name + ".", suffix=".tmp", delete=False) as stream:
            temporary = Path(stream.name)
            json.dump(result, stream, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
            stream.write("\n")
        os.replace(temporary, output)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--audio", required=True)
    parser.add_argument("--model-dir", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--speakers", type=int, default=0, help="0 detects speaker count automatically")
    args = parser.parse_args(argv)
    prior_handler = signal.signal(signal.SIGTERM, terminate_worker)
    try:
        audio, model_dir, output = validate_paths(args.audio, args.model_dir, args.output, args.speakers)
        try:
            np, sf, sherpa = (importlib.import_module(name) for name in ("numpy", "soundfile", "sherpa_onnx"))
        except ImportError as error:
            raise ValueError("Install the speaker worker dependencies: python -m pip install -r requirements-diarization.txt") from error
        diarizer = create_diarizer(sherpa, model_dir, args.speakers)
        samples, duration = load_audio(audio, diarizer.sample_rate, np, sf)
        raw = diarizer.process(samples).sort_by_start_time()
        write_result(output, normalize_segments(raw, duration))
        return 0
    except Exception as error:
        print(f"Speaker labels: {str(error)[:4096]}", file=sys.stderr)
        return 1
    finally:
        signal.signal(signal.SIGTERM, prior_handler)


if __name__ == "__main__":
    sys.exit(main())
