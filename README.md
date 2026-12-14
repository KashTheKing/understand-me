<img src="assets/icon.svg" width="64" height="64" alt="">

# understand-me

A transcription engine that hears how you say things, not only what you say. It watches
your camera and listens to your microphone, and writes a transcript where every line
carries its delivery: tone, loudness, pace, pitch, pauses, expression and posture.

![The app while a sentence is being spoken: face mesh and shoulder line over the camera, live captions, and the first transcript line](assets/talking.png)

*While talking: the tracker outline and captions take the colour of the current tone, and
the meters underneath move with your voice, face and body.*

![The app after three sentences: the transcript shows each line with its tone, cues, pitch, loudness and pace](assets/transcript.png)

*After three sentences: each transcript line keeps its tone, its cues and its numbers.*

Both screenshots are from an automated test run, not a person at a webcam: the camera was
fed a still photo (NASA's public-domain portrait of astronaut Eileen Collins) and the
microphone a computer-generated voice. That is why the camera menu shows a file name.

## Try it

You need Brave, Edge or Chrome, a camera, a microphone, and Python 3 for the local server.

```
git clone https://github.com/KashTheKing/understand-me
cd understand-me
npm start
```

Leave that terminal open and go to http://127.0.0.1:8321. You should see this in the
terminal, with one more line for every file the page loads:

```
Serving HTTP on 127.0.0.1 port 8321 (http://127.0.0.1:8321/) ...
127.0.0.1 - - [14/Dec/2026 08:12:41] "GET / HTTP/1.1" 200 -
```

On macOS and Linux the command is usually `python3`, so run
`python3 -m http.server 8321 --bind 127.0.0.1` in the folder instead of `npm start`. The same
line with `python` works on Windows without npm. Any
static server works, but the address must be `localhost` or `127.0.0.1`, or the browser
will not allow the camera.

Then:

1. Press **Start** and allow the camera and microphone.
2. Pick your camera and microphone from the two menus at the top. The names fill in after
   the first Start, and your choice is remembered.
3. Wait for the chip at the top right of the camera to say `words gpu` or `words cpu`. The
   first run downloads the speech model (about 205 MB with a GPU, 40 MB without) and the
   status line shows the progress. After that it loads from the browser's cache in a few
   seconds.
4. Say an ordinary sentence. It sets your baseline, so say it the way you usually talk.

Things to try after that:

| Do this | Look for |
|---------|----------|
| Ask a question, with your voice going up at the end | `questioning`, `rising at the end` |
| Speak louder and faster, smiling | `excited`, `loudly`, `quickly`, `smiling` |
| Stop for half a second in the middle of a sentence | `…` where you stopped, and `hesitant` if you do it a lot |
| Speak quietly | `soft`, `quietly` |
| Nod, shake your head, shrug, lean towards the camera, move your hands | the tag above your head and the cues under the line |
| Talk while the room is noisy | if the noise is read as a voice, raise the **mic gate** slider |

If no transcript appears, talk and watch the **loudness** bar. If it does not move, the
wrong microphone is selected.

## What you see

- **Camera** with a face mesh, body skeleton and hand skeletons drawn over you, a tag
  above your head with what your face and body are doing, and captions that update about
  once a second while you talk.
- **Transcript**, one line per phrase, a moment after you pause. Bigger words were louder, words higher on the line were higher in
  pitch, and `…` marks a pause. Under each line: the tone and the cues behind it, for
  example `(loudly, quickly, rising at the end · smiling · leaning in)`.
- **Meters** for pitch, loudness, expressions, lean, hand motion and head pose.

The first sentence you say sets your baseline. "Louder" and "higher" are judged against
your own usual voice from then on.

## How it works

| File | What it is |
|------|------------|
| `engine.wat` | The engine, hand-written WebAssembly: pitch detection, pause and pace measurement, expression and posture reading, and the rules that turn them into a tone. Thresholds are at the top. |
| `engine.wasm` | `engine.wat` assembled. Rebuild with `npm run build` after editing the `.wat`. |
| `engine.js` | Loader. Copies samples into the engine and turns its numeric answers into words. |
| `words.js` | Speech to text: Whisper running in a worker on your machine (GPU if there is one). Returns each word with the time it was said. |
| `index.html` | The app: camera and microphone, MediaPipe face, pose and hand tracking, phrase cutting, drawing. |
| `check.mjs` | Engine self-check. Run with `npm run check`. |

## Limits

- Tested so far with a still photo and a computer-generated voice only, in Brave and Edge
  on Windows. Hands and a moving body have not been through that test.

- Tone labels are estimates from pitch, loudness, pace, expression and posture. They are
  not emotion recognition.
- Camera, voice and words are all processed on your device. Nothing you say or show is
  sent anywhere. The only downloads are the tracking and speech models.
- English only. For other languages, swap the model in `words.js` (see the note there).
- A transcript line appears after you pause for 0.8 s, plus the time the speech model
  takes. The chip at the top right of the camera shows that time, for example
  `words gpu 2.0s`. Measured on an RTX 2060: about 2 s when the machine is otherwise
  free, 5 to 10 s while something else (a compile, say) is using all the CPU.
- Per-word emphasis is approximate. A word made 8 dB louder scores clearly higher, but
  short words can swing by a third of the scale from one take to the next.
- Pace is counted in standard-length words (1.3 syllables) within one phrase, where about
  220 a minute is ordinary. That is why the numbers run higher than the usual 150.
- If room noise reads as voice, raise the **mic gate** slider. If quiet speech is missed,
  lower it.
