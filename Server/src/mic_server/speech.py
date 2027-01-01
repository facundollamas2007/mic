"""The real models, on the graphics card: what was said, who was talking, and how each voice sounds."""

from collections.abc import Mapping, Sequence
from pathlib import Path
from types import TracebackType
from typing import Self

import kaldi_native_fbank
import numpy as np
import onnxruntime
import transcribe_cpp

from .attribution import Activity, SpokenWord
from .audio import SAMPLE_RATE, Samples, decode
from .people import Voiceprint
from .processing import Clip, ModelsUnavailable, Recognition
from .segments import Segment
from .stream import Clock, Piece, clean_speech, spread
from .timeline import Interval

# Recordings closer than this are one continuous sound.
JOINED_SECONDS = 1.0
LANGUAGE = "es"


class WholeSegment:
    """The phone keeps only audio with voices, so there is nothing left to detect here."""

    def detect(self, segment: Segment) -> Sequence[Interval]:
        return [Interval(0.0, segment.seconds)] if segment.packets else []


class VoiceModel:
    """WeSpeaker, the same model the phone uses, so a voice is the same person on both."""

    def __init__(self, path: Path) -> None:
        options = onnxruntime.SessionOptions()
        options.intra_op_num_threads = 2
        self._session = onnxruntime.InferenceSession(str(path), options, providers=["CPUExecutionProvider"])
        self._input = self._session.get_inputs()[0].name

    def embed(self, samples: Samples) -> Samples:
        options = kaldi_native_fbank.FbankOptions()
        options.frame_opts.dither = 0.0
        options.frame_opts.window_type = "hamming"
        options.mel_opts.num_bins = 80
        bank = kaldi_native_fbank.OnlineFbank(options)
        bank.accept_waveform(SAMPLE_RATE, (samples * 32768).tolist())
        bank.input_finished()
        features = np.stack([bank.get_frame(index) for index in range(bank.num_frames_ready)])
        features = (features - features.mean(axis=0)).astype(np.float32)
        vector: Samples = self._session.run(None, {self._input: features[None]})[0][0]
        return vector / max(float(np.linalg.norm(vector)), 1e-9)


class CardRecognizer:
    """Holds the models on the card while it is open. Whoever uses it must have its turn on the card."""

    def __init__(self, models: Path) -> None:
        self._transcriber = transcribe_cpp.Model(models / "transcriber.gguf", backend="cuda")
        self._diarizer = transcribe_cpp.Model(models / "diarization.gguf", backend="cuda")
        self._voices = VoiceModel(models / "voices.onnx")

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self, kind: type[BaseException] | None, error: BaseException | None, trace: TracebackType | None
    ) -> None:
        self._transcriber.close()
        self._diarizer.close()

    def recognize(self, clip: Clip) -> Recognition:
        try:
            return self._recognize(clip)
        except (transcribe_cpp.BackendError, MemoryError) as error:
            raise ModelsUnavailable from error

    def _recognize(self, clip: Clip) -> Recognition:
        sounds = [decode(segment) for _, segment in clip.segments]
        pieces, position = [], 0.0
        for (offset, _), sound in zip(clip.segments, sounds, strict=True):
            pieces.append(Piece(position, offset, len(sound) / SAMPLE_RATE))
            position += len(sound) / SAMPLE_RATE
        if position < 0.1:
            return Recognition([], [])
        whole = np.concatenate(sounds)
        clock = Clock(pieces)

        words: list[SpokenWord] = []
        for run in _runs(pieces):
            first = round(run[0].stream * SAMPLE_RATE)
            last = round((run[-1].stream + run[-1].seconds) * SAMPLE_RATE)
            words += self._transcribe(whole[first:last], run[0].stream, clock)
        with self._diarizer.diarize_session() as session:
            activity = [
                Activity(chr(ord("A") + turn.speaker_id - 1), part)
                for turn in session.run(whole)
                for part in clock.parts(turn.t0_ms / 1000, turn.t1_ms / 1000)
            ]
        return Recognition(words, activity, self._fingerprints(activity, pieces, whole))

    def _transcribe(self, samples: Samples, start: float, clock: Clock) -> list[SpokenWord]:
        if len(samples) < SAMPLE_RATE // 10:
            return []
        with self._transcriber.session() as session:
            try:
                result = session.run(
                    samples, language=LANGUAGE, timestamps="word", transcript_style="verbatim"
                )
            except transcribe_cpp.OutputTruncated as error:
                # It started repeating itself in one stretch. What it understood is still good.
                if error.partial_result is None:
                    raise
                result = error.partial_result
        located = [
            SpokenWord(
                word.text.strip(),
                Interval(clock.at(start + word.t0_ms / 1000), clock.at(start + word.t0_ms / 1000) + length),
            )
            for word in result.words
            if word.text.strip()
            for length in [max(0.01, (word.t1_ms - word.t0_ms) / 1000)]
        ]
        if located or not result.text.strip():
            return located
        return [
            SpokenWord(word.text, Interval(clock.at(word.when.start), clock.at(word.when.start) + 0.1), True)
            for word in spread(result.text, start, start + len(samples) / SAMPLE_RATE)
        ]

    def _fingerprints(
        self, activity: Sequence[Activity], pieces: Sequence[Piece], whole: Samples
    ) -> Mapping[str, Voiceprint]:
        voices: dict[str, Voiceprint] = {}
        for speaker, spans in clean_speech(activity).items():
            vectors = []
            for span in spans:
                piece = next((p for p in reversed(pieces) if p.clip <= span.start), pieces[0])
                first = round((piece.stream + span.start - piece.clip) * SAMPLE_RATE)
                sound = whole[first : first + round(span.seconds * SAMPLE_RATE)]
                if len(sound) >= SAMPLE_RATE:
                    vectors.append(self._voices.embed(sound))
            if vectors:
                voices[speaker] = tuple(float(value) for value in np.mean(vectors, axis=0))
        return voices


def _runs(pieces: Sequence[Piece]) -> list[list[Piece]]:
    runs: list[list[Piece]] = []
    for piece in pieces:
        if runs and piece.clip - (runs[-1][-1].clip + runs[-1][-1].seconds) < JOINED_SECONDS:
            runs[-1].append(piece)
        else:
            runs.append([piece])
    return runs
