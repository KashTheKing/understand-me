;; understand-me delivery engine, hand-written WebAssembly.
;; Build: npm run build   (wat2wasm engine.wat -o engine.wasm)
;;
;; Turns raw voice, face and body samples into a description of HOW something
;; was said. Everything here is a heuristic on pitch, loudness, pace and
;; expression. It is not emotion recognition.
;;
;; engine.js copies samples in, calls a function, and turns the numbers that
;; come back into words. All the measuring and judging happens here.
;;
;; Memory map (byte offsets). engine.js repeats these; change both together.
;;       0  thresholds, f32 each (set in $init, tunable from JS)
;;     256  baseline: the speaker's usual  st, db, sw, sh  (NaN = not learned)
;;     320  result of describe / look:
;;            320 tone i32      324 voice bits i32  328 face bits i32  332 body bits i32
;;            336 voiced frames 340 pitch (st)      344 loudness (db)  348 pitch range
;;            352 end rise      356 words/minute    360 pauses         364 energy
;;            368 mood          372 shoulder width  376 shoulder gap   380 gesturing
;;    1024  audio buffer, up to 2048 f32
;;    9216  autocorrelation, one f32 per lag
;;   16384  frames, 64 bytes each, up to 1024
;;   81920  scratch A, 1024 f32
;;   86016  scratch B, 1024 f32
;;   90112  word end times, up to 256 f32
;;   91136  word styles, 3 f32 each: loud, pitch, pause
;;
;; A frame is 15 f32 (one sample every 40 ms):
;;    0 t (ms, from 0)   4 hz (0 = unvoiced)   8 db
;;   12 smile  16 browUp  20 browDown  24 frown  28 eyeWide  32 jaw   (0..1)
;;   36 yaw    40 nod     44 roll                                     (head pose)
;;   48 sw (shoulder width)   52 sh (shoulder-to-ear gap)
;;   56 hand (hand speed, shoulder-widths per second)
;; NaN in any field means "not seen".

(module
  (import "env" "log2" (func $log2 (param f64) (result f64)))
  (memory (export "memory") 2)

  ;; Thresholds, tuned by ear. Mics, rooms and faces differ, so engine.js
  ;; exposes each one by name (T.gate and so on) for tuning.
  (func $init
    (f32.store (i32.const 0)  (f32.const 0.004)) ;; gate: RMS below this is silence
    (f32.store (i32.const 4)  (f32.const 0.5))   ;; clarity: how periodic counts as voiced
    (f32.store (i32.const 8)  (f32.const 60))    ;; minHz
    (f32.store (i32.const 12) (f32.const 500))   ;; maxHz
    ;; 16 is free
    (f32.store (i32.const 20) (f32.const 450))   ;; pauseMs
    (f32.store (i32.const 24) (f32.const 4))     ;; loudDb: against your baseline
    (f32.store (i32.const 28) (f32.const 2))     ;; pitchSt: semitones against your baseline
    (f32.store (i32.const 32) (f32.const 9))     ;; livelySt: pitch range inside one utterance
    (f32.store (i32.const 36) (f32.const 4))     ;; flatSt
    (f32.store (i32.const 40) (f32.const 2.5))   ;; riseSt: last quarter against the rest
    (f32.store (i32.const 44) (f32.const 290))   ;; fastWpm: within one phrase, where ~220 is ordinary
    (f32.store (i32.const 48) (f32.const 150))   ;; slowWpm
    (f32.store (i32.const 52) (f32.const 0.4))   ;; smile
    (f32.store (i32.const 56) (f32.const 0.45))  ;; browUp
    (f32.store (i32.const 60) (f32.const 0.3))   ;; browDown
    (f32.store (i32.const 64) (f32.const 0.25))  ;; frown
    (f32.store (i32.const 68) (f32.const 0.3))   ;; eyeWide
    (f32.store (i32.const 72) (f32.const 0.08))  ;; lean: shoulder width change
    (f32.store (i32.const 76) (f32.const 0.15))  ;; shrug: shoulder gap shrinking
    (f32.store (i32.const 80) (f32.const 0.5))   ;; gesture: mean hand speed
    (f32.store (i32.const 84) (f32.const 0.03))  ;; nod: nose travel, in face widths
    (f32.store (i32.const 88) (f32.const 0.04))  ;; shake
    (f32.store (i32.const 92) (f32.const 0.2))   ;; tilt, radians
    (f32.store (i32.const 256) (f32.const nan))
    (f32.store (i32.const 260) (f32.const nan))
    (f32.store (i32.const 264) (f32.const nan))
    (f32.store (i32.const 268) (f32.const nan)))
  (start $init)

  ;; ------------------------------------------------------------ small helpers

  (func $at (param $p i32) (param $i i32) (result f32)
    (f32.load (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 2)))))

  (func $put (param $p i32) (param $i i32) (param $v f32)
    (f32.store (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 2))) (local.get $v)))

  ;; 1 for a real number, 0 for NaN and infinity
  (func $fin (param $x f32) (result i32)
    (f32.lt (f32.abs (local.get $x)) (f32.const inf)))

  ;; 1 for a real number that is not zero
  (func $has (param $x f32) (result i32)
    (i32.and (call $fin (local.get $x)) (f32.ne (local.get $x) (f32.const 0))))

  (func $clamp (param $x f32) (result f32)
    (f32.max (f32.const -1) (f32.min (f32.const 1) (local.get $x))))

  ;; pitch in semitones above 55 Hz
  (func $semis (param $hz f32) (result f32)
    (f32.mul (f32.const 12)
      (f32.demote_f64 (call $log2 (f64.promote_f32 (f32.div (local.get $hz) (f32.const 55)))))))

  ;; sum of a[i] * b[i]
  (func $dot (param $a i32) (param $b i32) (param $n i32) (result f32)
    (local $end i32) (local $s f32)
    (local.set $end (i32.add (local.get $a) (i32.shl (local.get $n) (i32.const 2))))
    (block $done
      (loop $next
        (br_if $done (i32.ge_u (local.get $a) (local.get $end)))
        (local.set $s (f32.add (local.get $s) (f32.mul (f32.load (local.get $a)) (f32.load (local.get $b)))))
        (local.set $a (i32.add (local.get $a) (i32.const 4)))
        (local.set $b (i32.add (local.get $b) (i32.const 4)))
        (br $next)))
    (local.get $s))

  (func $copy (param $src i32) (param $dst i32) (param $n i32)
    (block $done
      (loop $next
        (br_if $done (i32.le_s (local.get $n) (i32.const 0)))
        (f32.store (local.get $dst) (f32.load (local.get $src)))
        (local.set $src (i32.add (local.get $src) (i32.const 4)))
        (local.set $dst (i32.add (local.get $dst) (i32.const 4)))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (br $next))))

  ;; mean of n values, 0 when there are none
  (func $mean (param $p i32) (param $n i32) (result f32)
    (local $i i32) (local $s f32)
    (if (i32.le_s (local.get $n) (i32.const 0)) (then (return (f32.const 0))))
    (block $done
      (loop $next
        (br_if $done (i32.ge_s (local.get $i) (local.get $n)))
        (local.set $s (f32.add (local.get $s) (call $at (local.get $p) (local.get $i))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $next)))
    (f32.div (local.get $s) (f32.convert_i32_s (local.get $n))))

  ;; ponytail: insertion sort, fine for the 1024 values scratch can hold;
  ;; switch to a quickselect if frames ever outgrow that.
  (func $sort (param $p i32) (param $n i32)
    (local $i i32) (local $j i32) (local $v f32)
    (local.set $i (i32.const 1))
    (block $done
      (loop $outer
        (br_if $done (i32.ge_s (local.get $i) (local.get $n)))
        (local.set $v (call $at (local.get $p) (local.get $i)))
        (local.set $j (i32.sub (local.get $i) (i32.const 1)))
        (block $placed
          (loop $shift
            (br_if $placed (i32.lt_s (local.get $j) (i32.const 0)))
            (br_if $placed (i32.eqz (f32.gt (call $at (local.get $p) (local.get $j)) (local.get $v))))
            (call $put (local.get $p) (i32.add (local.get $j) (i32.const 1)) (call $at (local.get $p) (local.get $j)))
            (local.set $j (i32.sub (local.get $j) (i32.const 1)))
            (br $shift)))
        (call $put (local.get $p) (i32.add (local.get $j) (i32.const 1)) (local.get $v))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $outer))))

  ;; quantile of n sorted values, 0 when there are none
  (func $q (param $p i32) (param $n i32) (param $frac f64) (result f32)
    (if (i32.le_s (local.get $n) (i32.const 0)) (then (return (f32.const 0))))
    (call $at (local.get $p)
      (i32.trunc_sat_f64_s
        (f64.mul (local.get $frac) (f64.convert_i32_s (i32.sub (local.get $n) (i32.const 1)))))))

  ;; copies the real values of one frame field into dst, returns how many
  (func $col (param $p i32) (param $n i32) (param $off i32) (param $dst i32) (result i32)
    (local $k i32) (local $v f32)
    (local.set $p (i32.add (local.get $p) (local.get $off)))
    (block $done
      (loop $next
        (br_if $done (i32.le_s (local.get $n) (i32.const 0)))
        (local.set $v (f32.load (local.get $p)))
        (if (call $fin (local.get $v))
          (then
            (call $put (local.get $dst) (local.get $k) (local.get $v))
            (local.set $k (i32.add (local.get $k) (i32.const 1)))))
        (local.set $p (i32.add (local.get $p) (i32.const 64)))
        (local.set $n (i32.sub (local.get $n) (i32.const 1)))
        (br $next)))
    (local.get $k))

  ;; mean of one frame field (uses scratch A)
  (func $colmean (param $p i32) (param $n i32) (param $off i32) (result f32)
    (call $mean (i32.const 81920)
      (call $col (local.get $p) (local.get $n) (local.get $off) (i32.const 81920))))

  ;; -------------------------------------------------------------------- voice

  (func $rms (export "rms") (param $p i32) (param $n i32) (result f32)
    (f32.sqrt (f32.div
      (call $dot (local.get $p) (local.get $p) (local.get $n))
      (f32.convert_i32_s (local.get $n)))))

  ;; Pitch by autocorrelation. Returns Hz, or 0 for silence and unpitched sound.
  (func (export "pitch") (param $p i32) (param $n i32) (param $sr f32) (param $gate f32) (result f32)
    (local $minLag i32) (local $maxLag i32) (local $m i32) (local $lag i32)
    (local $s f32) (local $peak f32) (local $a f32) (local $b f32) (local $c f32) (local $d f32)
    (if (f32.lt (call $rms (local.get $p) (local.get $n)) (local.get $gate))
      (then (return (f32.const 0))))
    ;; maxLag = min(sr / minHz, n / 2 - 1),  minLag = sr / maxHz
    (local.set $maxLag (i32.trunc_sat_f32_s (f32.div (local.get $sr) (f32.load (i32.const 8)))))
    (local.set $lag (i32.sub (i32.shr_u (local.get $n) (i32.const 1)) (i32.const 1)))
    (if (i32.gt_s (local.get $maxLag) (local.get $lag)) (then (local.set $maxLag (local.get $lag))))
    (local.set $minLag (i32.trunc_sat_f32_s (f32.div (local.get $sr) (f32.load (i32.const 12)))))
    (local.set $m (i32.sub (i32.sub (local.get $n) (local.get $maxLag)) (i32.const 1)))
    ;; correlate the first m samples against themselves at every lag from
    ;; minLag - 1 to maxLag + 1, remembering the strongest
    (local.set $lag (i32.sub (local.get $minLag) (i32.const 1)))
    (block $done
      (loop $next
        (br_if $done (i32.gt_s (local.get $lag) (i32.add (local.get $maxLag) (i32.const 1))))
        (local.set $s (call $dot
          (local.get $p)
          (i32.add (local.get $p) (i32.shl (local.get $lag) (i32.const 2)))
          (local.get $m)))
        (call $put (i32.const 9216) (local.get $lag) (local.get $s))
        (if (i32.and
              (i32.and (i32.ge_s (local.get $lag) (local.get $minLag)) (i32.le_s (local.get $lag) (local.get $maxLag)))
              (f32.gt (local.get $s) (local.get $peak)))
          (then (local.set $peak (local.get $s))))
        (local.set $lag (i32.add (local.get $lag) (i32.const 1)))
        (br $next)))
    ;; not periodic enough to be a voice
    (if (f32.lt (local.get $peak)
          (f32.mul (f32.load (i32.const 4)) (call $dot (local.get $p) (local.get $p) (local.get $m))))
      (then (return (f32.const 0))))
    ;; the first strong peak, not the strongest: a lower octave matches just as well
    (local.set $lag (local.get $minLag))
    (block $none
      (loop $next
        (br_if $none (i32.gt_s (local.get $lag) (local.get $maxLag)))
        (local.set $a (call $at (i32.const 9216) (i32.sub (local.get $lag) (i32.const 1))))
        (local.set $c (call $at (i32.const 9216) (local.get $lag)))
        (local.set $b (call $at (i32.const 9216) (i32.add (local.get $lag) (i32.const 1))))
        (if (i32.and
              (i32.and
                (f32.ge (local.get $c) (f32.mul (f32.const 0.9) (local.get $peak)))
                (f32.gt (local.get $c) (local.get $a)))
              (f32.ge (local.get $c) (local.get $b)))
          (then
            ;; fit a parabola through the three points for a sub-sample lag
            (local.set $d (f32.add (f32.sub (local.get $a) (f32.mul (f32.const 2) (local.get $c))) (local.get $b)))
            (return (f32.div (local.get $sr)
              (f32.add (f32.convert_i32_s (local.get $lag))
                (select
                  (f32.div (f32.sub (local.get $a) (local.get $b)) (f32.mul (f32.const 2) (local.get $d)))
                  (f32.const 0)
                  (f32.ne (local.get $d) (f32.const 0))))))))
        (local.set $lag (i32.add (local.get $lag) (i32.const 1)))
        (br $next)))
    (f32.const 0))

  ;; ------------------------------------------------------------ face and body

  ;; Counts direction changes bigger than amp. Two or more is a nod or a shake.
  (func $reversals (export "reversals") (param $p i32) (param $n i32) (param $amp f32) (result i32)
    (local $i i32) (local $dir i32) (local $count i32) (local $v f32) (local $ext f32)
    (if (i32.le_s (local.get $n) (i32.const 0)) (then (return (i32.const 0))))
    (local.set $ext (f32.load (local.get $p)))
    (block $done
      (loop $next
        (br_if $done (i32.ge_s (local.get $i) (local.get $n)))
        (local.set $v (call $at (local.get $p) (local.get $i)))
        (if (i32.and (i32.ge_s (local.get $dir) (i32.const 0))
                     (f32.lt (local.get $v) (f32.sub (local.get $ext) (local.get $amp))))
          (then
            (local.set $count (i32.add (local.get $count) (i32.ne (local.get $dir) (i32.const 0))))
            (local.set $dir (i32.const -1))
            (local.set $ext (local.get $v)))
          (else
            (if (i32.and (i32.le_s (local.get $dir) (i32.const 0))
                         (f32.gt (local.get $v) (f32.add (local.get $ext) (local.get $amp))))
              (then
                (local.set $count (i32.add (local.get $count) (i32.ne (local.get $dir) (i32.const 0))))
                (local.set $dir (i32.const 1))
                (local.set $ext (local.get $v)))
              (else
                ;; still heading the same way: follow the extreme
                (if (i32.or
                      (i32.and (i32.gt_s (local.get $dir) (i32.const 0)) (f32.gt (local.get $v) (local.get $ext)))
                      (i32.and (i32.lt_s (local.get $dir) (i32.const 0)) (f32.lt (local.get $v) (local.get $ext))))
                  (then (local.set $ext (local.get $v))))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $next)))
    (local.get $count))

  ;; What the face and body are doing over n frames starting at p.
  ;; Writes face bits, body bits, mood, shoulder width, shoulder gap, gesturing.
  ;;   face: 1 smiling  2 eyebrows raised  4 brow furrowed  8 frowning  16 eyes wide
  ;;   body: 1 nodding  2 shaking head  4 head tilted  8 leaning in
  ;;         16 leaning back  32 shrugging  64 gesturing
  (func $look (export "look") (param $p i32) (param $n i32)
    (local $face i32) (local $body i32) (local $count i32) (local $gesture i32)
    (local $smile f32) (local $furrow f32) (local $frown f32) (local $sw f32) (local $sh f32) (local $x f32)
    (local.set $smile (call $colmean (local.get $p) (local.get $n) (i32.const 12)))
    (local.set $furrow (call $colmean (local.get $p) (local.get $n) (i32.const 20)))
    (local.set $frown (call $colmean (local.get $p) (local.get $n) (i32.const 24)))
    (if (f32.gt (local.get $smile) (f32.load (i32.const 52)))
      (then (local.set $face (i32.or (local.get $face) (i32.const 1)))))
    (if (f32.gt (call $colmean (local.get $p) (local.get $n) (i32.const 16)) (f32.load (i32.const 56)))
      (then (local.set $face (i32.or (local.get $face) (i32.const 2)))))
    (if (f32.gt (local.get $furrow) (f32.load (i32.const 60)))
      (then (local.set $face (i32.or (local.get $face) (i32.const 4)))))
    (if (f32.gt (local.get $frown) (f32.load (i32.const 64)))
      (then (local.set $face (i32.or (local.get $face) (i32.const 8)))))
    (if (f32.gt (call $colmean (local.get $p) (local.get $n) (i32.const 28)) (f32.load (i32.const 68)))
      (then (local.set $face (i32.or (local.get $face) (i32.const 16)))))

    ;; head: nod, shake, tilt
    (if (i32.ge_s
          (call $reversals (i32.const 81920)
            (call $col (local.get $p) (local.get $n) (i32.const 40) (i32.const 81920))
            (f32.load (i32.const 84)))
          (i32.const 2))
      (then (local.set $body (i32.or (local.get $body) (i32.const 1)))))
    (if (i32.ge_s
          (call $reversals (i32.const 81920)
            (call $col (local.get $p) (local.get $n) (i32.const 36) (i32.const 81920))
            (f32.load (i32.const 88)))
          (i32.const 2))
      (then (local.set $body (i32.or (local.get $body) (i32.const 2)))))
    (if (f32.gt (f32.abs (call $colmean (local.get $p) (local.get $n) (i32.const 44))) (f32.load (i32.const 92)))
      (then (local.set $body (i32.or (local.get $body) (i32.const 4)))))

    ;; lean: shoulders wider or narrower than usual
    (local.set $sw (call $colmean (local.get $p) (local.get $n) (i32.const 48)))
    (local.set $x (f32.load (i32.const 264)))
    (if (i32.and (call $has (local.get $x)) (call $has (local.get $sw)))
      (then
        (local.set $x (f32.sub (f32.div (local.get $sw) (local.get $x)) (f32.const 1)))
        (if (f32.gt (local.get $x) (f32.load (i32.const 72)))
          (then (local.set $body (i32.or (local.get $body) (i32.const 8)))))
        (if (f32.lt (local.get $x) (f32.neg (f32.load (i32.const 72))))
          (then (local.set $body (i32.or (local.get $body) (i32.const 16)))))))

    ;; shrug: shoulders came up toward the ears at some point
    (local.set $count (call $col (local.get $p) (local.get $n) (i32.const 52) (i32.const 81920)))
    (local.set $sh (call $mean (i32.const 81920) (local.get $count)))
    (local.set $x (f32.load (i32.const 268)))
    (if (i32.and (call $has (local.get $x)) (i32.gt_s (local.get $count) (i32.const 0)))
      (then
        (call $sort (i32.const 81920) (local.get $count))
        (if (f32.lt
              (f32.sub (f32.div (call $q (i32.const 81920) (local.get $count) (f64.const 0.1)) (local.get $x)) (f32.const 1))
              (f32.neg (f32.load (i32.const 76))))
          (then (local.set $body (i32.or (local.get $body) (i32.const 32)))))))

    ;; gesturing: hands in view for a third of the frames, and moving
    (local.set $count (call $col (local.get $p) (local.get $n) (i32.const 56) (i32.const 81920)))
    (local.set $gesture
      (i32.and
        (f32.gt (f32.convert_i32_s (local.get $count)) (f32.mul (f32.convert_i32_s (local.get $n)) (f32.const 0.3)))
        (f32.gt (call $mean (i32.const 81920) (local.get $count)) (f32.load (i32.const 80)))))
    (if (local.get $gesture)
      (then (local.set $body (i32.or (local.get $body) (i32.const 64)))))

    (i32.store (i32.const 328) (local.get $face))
    (i32.store (i32.const 332) (local.get $body))
    (f32.store (i32.const 368) (f32.sub (local.get $smile) (f32.max (local.get $frown) (local.get $furrow))))
    (f32.store (i32.const 372) (select (local.get $sw) (f32.const nan) (call $has (local.get $sw))))
    (f32.store (i32.const 376) (select (local.get $sh) (f32.const nan) (call $has (local.get $sh))))
    (f32.store (i32.const 380) (f32.convert_i32_s (local.get $gesture))))

  ;; ------------------------------------------------------------------- fusion

  ;; How the n frames at 16384 were delivered, given how many words they held.
  ;; Judged against the baseline at 256; with none, nothing is "louder" or
  ;; "higher". Returns 0 when nothing was voiced, else 1 with the result at 320.
  ;;   voice: 1 loudly  2 quietly  4 quickly  8 slowly  16 higher than usual
  ;;          32 lower than usual  64 lots of melody  128 flat  256 rising at the end
  ;;   tone:  0 even  1 excited  2 intense  3 emphatic  4 hesitant
  ;;          5 questioning  6 warm  7 serious  8 soft  9 flat
  (func (export "describe") (param $n i32) (param $words i32) (result i32)
    (local $i i32) (local $a i32) (local $b i32) (local $p i32) (local $m i32) (local $fp i32)
    (local $voiced i32) (local $cut i32) (local $pauses i32) (local $voice i32) (local $tone i32) (local $enough i32)
    (local $t f32) (local $hz f32) (local $db f32) (local $mid f32) (local $range f32) (local $secs f32)
    (local $wpm f32) (local $quiet f32) (local $from f32) (local $rise f32)
    (local $dbRel f32) (local $stRel f32) (local $energy f32) (local $mood f32)

    ;; trim to the first and last voiced frame
    (local.set $a (i32.const -1))
    (block $done
      (loop $next
        (br_if $done (i32.ge_s (local.get $i) (local.get $n)))
        (if (f32.ne (f32.load (i32.add (i32.const 16388) (i32.shl (local.get $i) (i32.const 6)))) (f32.const 0))
          (then
            (if (i32.lt_s (local.get $a) (i32.const 0)) (then (local.set $a (local.get $i))))
            (local.set $b (local.get $i))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $next)))
    (if (i32.lt_s (local.get $a) (i32.const 0)) (then (return (i32.const 0))))
    (local.set $p (i32.add (i32.const 16384) (i32.shl (local.get $a) (i32.const 6))))
    (local.set $m (i32.add (i32.sub (local.get $b) (local.get $a)) (i32.const 1)))

    ;; one pass: pitch of every voiced frame into scratch B, loudness, pauses
    (local.set $from (f32.const -1))
    (local.set $i (i32.const 0))
    (block $done
      (loop $next
        (br_if $done (i32.ge_s (local.get $i) (local.get $m)))
        (local.set $fp (i32.add (local.get $p) (i32.shl (local.get $i) (i32.const 6))))
        (local.set $t (f32.load (local.get $fp)))
        (local.set $hz (f32.load (i32.add (local.get $fp) (i32.const 4))))
        (if (f32.ne (local.get $hz) (f32.const 0))
          (then
            (call $put (i32.const 86016) (local.get $voiced) (call $semis (local.get $hz)))
            (local.set $voiced (i32.add (local.get $voiced) (i32.const 1)))
            (local.set $db (f32.add (local.get $db) (f32.load (i32.add (local.get $fp) (i32.const 8)))))
            ;; a silence just ended: long enough to be a pause?
            (if (i32.and
                  (f32.ge (local.get $from) (f32.const 0))
                  (f32.ge (f32.sub (local.get $t) (local.get $from)) (f32.load (i32.const 20))))
              (then
                (local.set $pauses (i32.add (local.get $pauses) (i32.const 1)))
                (local.set $quiet (f32.add (local.get $quiet) (f32.sub (local.get $t) (local.get $from))))))
            (local.set $from (f32.const -1)))
          (else
            (if (f32.lt (local.get $from) (f32.const 0)) (then (local.set $from (local.get $t))))))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $next)))
    (local.set $db (f32.div (local.get $db) (f32.convert_i32_s (local.get $voiced))))
    (local.set $enough (i32.ge_s (local.get $voiced) (i32.const 12)))   ;; about half a second of voice

    ;; pace
    (local.set $secs (f32.max (f32.const 0.3)
      (f32.div
        (f32.sub (f32.load (i32.add (local.get $p) (i32.shl (i32.sub (local.get $m) (i32.const 1)) (i32.const 6))))
                 (f32.load (local.get $p)))
        (f32.const 1000))))
    (if (i32.ge_s (local.get $words) (i32.const 4))
      (then (local.set $wpm
        (f32.mul (f32.div (f32.convert_i32_s (local.get $words)) (local.get $secs)) (f32.const 60)))))

    ;; pitch: middle, and the range between the 10th and 90th percentile
    (call $copy (i32.const 86016) (i32.const 81920) (local.get $voiced))
    (call $sort (i32.const 81920) (local.get $voiced))
    (local.set $mid (call $q (i32.const 81920) (local.get $voiced) (f64.const 0.5)))
    (local.set $range (f32.sub
      (call $q (i32.const 81920) (local.get $voiced) (f64.const 0.9))
      (call $q (i32.const 81920) (local.get $voiced) (f64.const 0.1))))

    ;; rise: middle pitch of the last quarter minus that of the rest
    (if (local.get $enough)
      (then
        (local.set $cut (i32.shr_u (i32.mul (local.get $voiced) (i32.const 3)) (i32.const 2)))
        (local.set $i (i32.sub (local.get $voiced) (local.get $cut)))
        (call $copy (i32.add (i32.const 86016) (i32.shl (local.get $cut) (i32.const 2))) (i32.const 81920) (local.get $i))
        (call $sort (i32.const 81920) (local.get $i))
        (local.set $rise (call $q (i32.const 81920) (local.get $i) (f64.const 0.5)))
        (call $copy (i32.const 86016) (i32.const 81920) (local.get $cut))
        (call $sort (i32.const 81920) (local.get $cut))
        (local.set $rise (f32.sub (local.get $rise) (call $q (i32.const 81920) (local.get $cut) (f64.const 0.5))))))

    ;; against the speaker's usual loudness and pitch, when known
    (local.set $t (f32.load (i32.const 260)))
    (if (f32.eq (local.get $t) (local.get $t))
      (then (local.set $dbRel (f32.sub (local.get $db) (local.get $t)))))
    (local.set $t (f32.load (i32.const 256)))
    (if (f32.eq (local.get $t) (local.get $t))
      (then (local.set $stRel (f32.sub (local.get $mid) (local.get $t)))))

    (call $look (local.get $p) (local.get $m))
    (local.set $mood (f32.load (i32.const 368)))

    ;; voice cues
    (if (f32.gt (f32.abs (local.get $dbRel)) (f32.load (i32.const 24)))
      (then (local.set $voice (i32.or (local.get $voice)
        (select (i32.const 1) (i32.const 2) (f32.gt (local.get $dbRel) (f32.const 0)))))))
    (if (f32.gt (local.get $wpm) (f32.const 0))
      (then
        (if (f32.gt (local.get $wpm) (f32.load (i32.const 44)))
          (then (local.set $voice (i32.or (local.get $voice) (i32.const 4)))))
        (if (f32.lt (local.get $wpm) (f32.load (i32.const 48)))
          (then (local.set $voice (i32.or (local.get $voice) (i32.const 8)))))))
    (if (f32.gt (f32.abs (local.get $stRel)) (f32.load (i32.const 28)))
      (then (local.set $voice (i32.or (local.get $voice)
        (select (i32.const 16) (i32.const 32) (f32.gt (local.get $stRel) (f32.const 0)))))))
    (if (i32.and (local.get $enough) (f32.gt (local.get $range) (f32.load (i32.const 32))))
      (then (local.set $voice (i32.or (local.get $voice) (i32.const 64)))))
    (if (i32.and (local.get $enough) (f32.lt (local.get $range) (f32.load (i32.const 36))))
      (then (local.set $voice (i32.or (local.get $voice) (i32.const 128)))))
    (if (f32.gt (local.get $rise) (f32.load (i32.const 40)))
      (then (local.set $voice (i32.or (local.get $voice) (i32.const 256)))))

    ;; energy: louder, higher, more melodic, faster, hands moving
    (local.set $energy (f32.add
      (call $clamp (f32.div (local.get $dbRel) (f32.const 6)))
      (call $clamp (f32.div (local.get $stRel) (f32.const 3)))))
    (if (local.get $enough)
      (then (local.set $energy (f32.add (local.get $energy)
        (f32.mul (f32.const 0.7) (call $clamp (f32.div (f32.sub (local.get $range) (f32.const 6.5)) (f32.const 3.5))))))))
    (if (f32.gt (local.get $wpm) (f32.const 0))
      (then (local.set $energy (f32.add (local.get $energy)
        (f32.mul (f32.const 0.7) (call $clamp (f32.div (f32.sub (local.get $wpm) (f32.const 220)) (f32.const 70))))))))
    (if (f32.ne (f32.load (i32.const 380)) (f32.const 0))
      (then (local.set $energy (f32.add (local.get $energy) (f32.const 0.5)))))

    ;; tone: the first rule that fits wins
    (block $picked
      (if (f32.ge (local.get $energy) (f32.const 1.4))
        (then
          (local.set $tone
            (select (i32.const 1)
              (select (i32.const 2) (i32.const 3) (f32.lt (local.get $mood) (f32.const -0.2)))
              (f32.gt (local.get $mood) (f32.const 0.25))))
          (br $picked)))
      ;; hesitant: silence is a third of it, or it paused and was slow
      (local.set $tone (i32.const 4))
      (br_if $picked (i32.or
        (f32.gt (f32.div (local.get $quiet) (f32.mul (local.get $secs) (f32.const 1000))) (f32.const 0.3))
        (i32.and
          (i32.gt_s (local.get $pauses) (i32.const 0))
          (i32.and (f32.gt (local.get $wpm) (f32.const 0)) (f32.lt (local.get $wpm) (f32.load (i32.const 48)))))))
      (local.set $tone (i32.const 5))
      (br_if $picked (f32.gt (local.get $rise) (f32.load (i32.const 40))))
      (local.set $tone (i32.const 6))
      (br_if $picked (f32.gt (local.get $mood) (f32.const 0.3)))
      (local.set $tone (i32.const 7))
      (br_if $picked (f32.lt (local.get $mood) (f32.const -0.25)))
      (local.set $tone (i32.const 8))
      (br_if $picked (f32.le (local.get $energy) (f32.const -1.2)))
      (local.set $tone (i32.const 9))
      (br_if $picked (i32.and (local.get $enough) (f32.lt (local.get $range) (f32.load (i32.const 36)))))
      (local.set $tone (i32.const 0)))

    (i32.store (i32.const 320) (local.get $tone))
    (i32.store (i32.const 324) (local.get $voice))
    (f32.store (i32.const 336) (f32.convert_i32_s (local.get $voiced)))
    (f32.store (i32.const 340) (local.get $mid))
    (f32.store (i32.const 344) (local.get $db))
    (f32.store (i32.const 348) (local.get $range))
    (f32.store (i32.const 352) (local.get $rise))
    (f32.store (i32.const 356) (local.get $wpm))
    (f32.store (i32.const 360) (f32.convert_i32_s (local.get $pauses)))
    (f32.store (i32.const 364) (local.get $energy))
    (i32.const 1))

  ;; Moves one baseline value a quarter of the way toward a new reading.
  (func $blend (param $base i32) (param $stat i32)
    (local $v f32) (local $old f32)
    (local.set $v (f32.load (local.get $stat)))
    (if (i32.eqz (call $fin (local.get $v))) (then (return)))
    (local.set $old (f32.load (local.get $base)))
    (f32.store (local.get $base)
      (select
        (f32.add (local.get $old) (f32.mul (f32.const 0.25) (f32.sub (local.get $v) (local.get $old))))
        (local.get $v)
        (f32.eq (local.get $old) (local.get $old)))))

  ;; Folds the result at 320 into the baseline at 256. A moving average, so the
  ;; baseline follows the speaker through a session.
  (func (export "learn")
    (if (f32.lt (f32.load (i32.const 336)) (f32.const 12)) (then (return)))
    (call $blend (i32.const 256) (i32.const 340))
    (call $blend (i32.const 260) (i32.const 344))
    (call $blend (i32.const 264) (i32.const 372))
    (call $blend (i32.const 268) (i32.const 376)))

  ;; Per-word emphasis against the rest of the utterance. Word i ended at
  ;; times[i] (at 90112); the first began at start. Writes three f32 per word at
  ;; 91136: loud and pitch in -1..1, and 1 if a silence came before the word.
  ;; A silence keeps counting across word boundaries and is marked once, on the
  ;; word where it reaches pauseMs.
  (func (export "words") (param $n i32) (param $count i32) (param $start f32)
    (local $i i32) (local $w i32) (local $fp i32) (local $voiced i32) (local $out i32)
    (local $marked i32) (local $pause i32)
    (local $t f32) (local $from f32) (local $to f32) (local $db0 f32) (local $st0 f32)
    (local $db f32) (local $st f32) (local $run f32)

    ;; pitch of every frame into scratch B (0 for unvoiced), and the
    ;; utterance's mean loudness and pitch
    (block $done
      (loop $next
        (br_if $done (i32.ge_s (local.get $i) (local.get $n)))
        (local.set $fp (i32.add (i32.const 16384) (i32.shl (local.get $i) (i32.const 6))))
        (local.set $st (f32.const 0))
        (if (f32.ne (f32.load (i32.add (local.get $fp) (i32.const 4))) (f32.const 0))
          (then
            (local.set $st (call $semis (f32.load (i32.add (local.get $fp) (i32.const 4)))))
            (local.set $voiced (i32.add (local.get $voiced) (i32.const 1)))
            (local.set $db0 (f32.add (local.get $db0) (f32.load (i32.add (local.get $fp) (i32.const 8)))))
            (local.set $st0 (f32.add (local.get $st0) (local.get $st)))))
        (call $put (i32.const 86016) (local.get $i) (local.get $st))
        (local.set $i (i32.add (local.get $i) (i32.const 1)))
        (br $next)))
    (if (local.get $voiced)
      (then
        (local.set $db0 (f32.div (local.get $db0) (f32.convert_i32_s (local.get $voiced))))
        (local.set $st0 (f32.div (local.get $st0) (f32.convert_i32_s (local.get $voiced))))))

    (local.set $from (local.get $start))
    (local.set $run (f32.const -1))
    (block $done
      (loop $word
        (br_if $done (i32.ge_s (local.get $w) (local.get $count)))
        (local.set $to (call $at (i32.const 90112) (local.get $w)))
        (local.set $voiced (i32.const 0))
        (local.set $db (f32.const 0))
        (local.set $st (f32.const 0))
        (local.set $pause (i32.const 0))
        ;; the frames that fall inside this word
        (local.set $i (i32.const 0))
        (block $scanned
          (loop $frame
            (br_if $scanned (i32.ge_s (local.get $i) (local.get $n)))
            (local.set $fp (i32.add (i32.const 16384) (i32.shl (local.get $i) (i32.const 6))))
            (local.set $t (f32.load (local.get $fp)))
            (if (i32.and (f32.gt (local.get $t) (local.get $from)) (f32.le (local.get $t) (local.get $to)))
              (then
                (if (f32.ne (f32.load (i32.add (local.get $fp) (i32.const 4))) (f32.const 0))
                  (then
                    (local.set $voiced (i32.add (local.get $voiced) (i32.const 1)))
                    (local.set $db (f32.add (local.get $db) (f32.load (i32.add (local.get $fp) (i32.const 8)))))
                    (local.set $st (f32.add (local.get $st) (call $at (i32.const 86016) (local.get $i))))
                    (local.set $run (f32.const -1))
                    (local.set $marked (i32.const 0)))
                  (else
                    ;; a silence, possibly running on from the word before:
                    ;; mark it once, when it has lasted pauseMs
                    (if (f32.lt (local.get $run) (f32.const 0)) (then (local.set $run (local.get $t))))
                    (if (i32.and
                          (i32.eqz (local.get $marked))
                          (f32.ge (f32.sub (local.get $t) (local.get $run)) (f32.load (i32.const 20))))
                      (then
                        (local.set $pause (i32.const 1))
                        (local.set $marked (i32.const 1))))))))
            (local.set $i (i32.add (local.get $i) (i32.const 1)))
            (br $frame)))
        (local.set $out (i32.add (i32.const 91136) (i32.mul (local.get $w) (i32.const 12))))
        (f32.store (local.get $out) (f32.const 0))
        (f32.store (i32.add (local.get $out) (i32.const 4)) (f32.const 0))
        (if (local.get $voiced)
          (then
            (f32.store (local.get $out) (call $clamp (f32.div
              (f32.sub (f32.div (local.get $db) (f32.convert_i32_s (local.get $voiced))) (local.get $db0))
              (f32.const 6))))
            (f32.store (i32.add (local.get $out) (i32.const 4)) (call $clamp (f32.div
              (f32.sub (f32.div (local.get $st) (f32.convert_i32_s (local.get $voiced))) (local.get $st0))
              (f32.const 4))))))
        ;; a silence before the very first word is not a pause in the sentence
        (f32.store (i32.add (local.get $out) (i32.const 8))
          (f32.convert_i32_s (i32.and (local.get $pause) (i32.gt_s (local.get $w) (i32.const 0)))))
        (local.set $from (local.get $to))
        (local.set $w (i32.add (local.get $w) (i32.const 1)))
        (br $word)))))
