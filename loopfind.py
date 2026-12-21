#!/usr/bin/env python3
"""Find the best loop point(s) for a ZoneMusic track.

Approach:
  1. Load audio (mono, 22050 Hz) with librosa.
  2. Detect tempo + beat positions (so the loop lands on a downbeat).
  3. Take a 'tail' window (last few seconds before the end/fade) and find
     the earlier beat-aligned position whose chroma/MFCC window best matches
     it (cosine similarity). That is the loop start.
  4. Detect a fade-out / outro at the end so the loop end can cut before it.
  5. Report loop start (and loop end) in seconds and mm:ss.

Usage: loopfind.py <audiofile>
"""
import sys
import numpy as np
import librosa

PATH = sys.argv[1]

# ---- load ----
y, sr = librosa.load(PATH, sr=22050, mono=True)
dur = librosa.get_duration(y=y, sr=sr)
print(f"file: {PATH}")
print(f"duration: {dur:.2f}s ({int(dur//60)}:{dur%60:05.2f})")

# ---- tempo + beats ----
tempo, beats = librosa.beat.beat_track(y=y, sr=sr, units='time')
tempo_val = float(np.asarray(tempo).ravel()[0]) if np.asarray(tempo).size else 0.0
beat_times = beats  # seconds
print(f"tempo: {tempo_val:.1f} BPM, {len(beat_times)} beats")
if len(beat_times) < 4:
    print("too few beats detected; cannot snap loop to a beat")
    sys.exit(1)

# ---- features for similarity (chroma = pitch-class, robust to mix) ----
chroma = librosa.feature.chroma_cqt(y=y, sr=sr, hop_length=512)
# frames -> seconds
hop = 512 / sr
n_frames = chroma.shape[1]
frame_time = lambda f: f * hop

def window_feat(t0, t1):
    """Mean chroma vector over [t0, t1)."""
    f0 = max(0, int(t0 / hop))
    f1 = min(n_frames, int(t1 / hop))
    if f1 <= f0:
        return None
    v = chroma[:, f0:f1].mean(axis=1)
    n = np.linalg.norm(v)
    return v / n if n > 0 else None

def cos_sim(a, b):
    if a is None or b is None:
        return -1.0
    return float(np.dot(a, b))

# ---- detect fade-out / outro at the end ----
# RMS energy in 1s windows over the last 20s; a fade shows a steady drop.
rms = librosa.feature.rms(y=y, frame_length=2048, hop_length=512)[0]
rms_t = lambda f: f * hop
tail_start = max(0.0, dur - 20.0)
# find the last time the RMS is still >= 50% of the median RMS of the body
body_med = np.median(rms[int(30/hop):int(max(31, dur-25)/hop)]) if dur > 60 else np.median(rms)
fade_start = dur
for f in range(n_frames - 1, -1, -1):
    t = rms_t(f)
    if t < tail_start:
        break
    if rms[f] < 0.5 * body_med:
        fade_start = t
    else:
        break
print(f"fade/outro appears to start around: {fade_start:.2f}s ({int(fade_start//60)}:{fade_start%60:05.2f})" if fade_start < dur - 1 else "no clear fade-out in the last 20s")

# The loop should end before the fade (or at the file end if no fade).
loop_end = fade_start if fade_start < dur - 1 else dur
# Tail window: the last 4s before the loop end.
tail_t1 = loop_end
tail_t0 = max(0.0, tail_t1 - 4.0)
tail_v = window_feat(tail_t0, tail_t1)
print(f"tail reference window: {tail_t0:.2f}s - {tail_t1:.2f}s")

# ---- find best loop start: candidate = each beat in the body ----
# Exclude the intro (first 8s) and require the candidate to be well before the tail.
best = None  # (sim, t)
cands = []
for bt in beat_times:
    if bt < 8.0:
        continue
    if bt > tail_t0 - 4.0:
        continue
    # candidate window = 4s starting at this beat
    v = window_feat(bt, bt + 4.0)
    s = cos_sim(tail_v, v)
    cands.append((s, bt))
cands.sort(reverse=True)
print("\ntop 8 loop-start candidates (similarity to tail, beat-aligned):")
for s, bt in cands[:8]:
    print(f"  {bt:7.2f}s ({int(bt//60)}:{bt%60:05.2f})  sim={s:.4f}")

best_sim, best_t = cands[0]
# Prefer the EARLIEST candidate whose similarity is close to the best.
# For a repetitive track the best match is the repeat right before the tail
# (a tiny loop); the earliest good match is where the main section first
# appears, giving the full main-body loop.
threshold = best_sim - 0.01
early = [bt for s, bt in cands if s >= threshold]
early_t = min(early)
early_sim = next(s for s, bt in cands if bt == early_t)
print(f"\nBEST loop start (highest sim): {best_t:.2f}s  ({int(best_t//60)}:{best_t%60:05.2f})  sim={best_sim:.4f}")
print(f"EARLIEST good loop start:    {early_t:.2f}s  ({int(early_t//60)}:{early_t%60:05.2f})  sim={early_sim:.4f}  (within 0.01 of best)")
print(f"loop end:        {loop_end:.2f}s  ({int(loop_end//60)}:{loop_end%60:05.2f})")
print(f"\nRecommended loops.txt line (region):  <filename> {early_t:.1f} {loop_end:.1f}")
print(f"Recommended loops.txt line (to end):  <filename> {early_t:.1f}")
