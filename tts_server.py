"""JARVIS neural voice server (Kokoro, runs fully on-device).

Protocol: one JSON object per line on stdin:
    {"id": 1, "text": "Hello sir.", "voice": "bm_george", "speed": 1.0}
Replies one JSON line per request on stdout:
    {"id": 1, "path": "/tmp/jarvis-tts/1.wav"}   or   {"id": 1, "error": "..."}
Prints {"ready": true} once the model is loaded.
"""
import json
import os
import sys

import soundfile as sf
from kokoro_onnx import Kokoro

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = "/tmp/jarvis-tts"
os.makedirs(OUT, exist_ok=True)


def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def main():
    kokoro = Kokoro(os.path.join(HERE, "kokoro-v1.0.onnx"), os.path.join(HERE, "voices-v1.0.bin"))
    # Warm up so the first real reply is fast.
    kokoro.create("Ready.", voice="bm_george", speed=1.0, lang="en-gb")
    emit({"ready": True, "voices": sorted(kokoro.get_voices())})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        req_id = None
        try:
            req = json.loads(line)
            req_id = req.get("id")
            voice = req.get("voice", "bm_george")
            lang = "en-gb" if voice.startswith("b") else "en-us"
            samples, rate = kokoro.create(req["text"], voice=voice, speed=float(req.get("speed", 1.0)), lang=lang)
            path = os.path.join(OUT, f"{req_id}.wav")
            sf.write(path, samples, rate)
            emit({"id": req_id, "path": path})
        except Exception as e:  # keep serving
            emit({"id": req_id, "error": str(e)})


if __name__ == "__main__":
    main()
