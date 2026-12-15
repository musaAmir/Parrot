import { VoiceDemo } from './voice-demo.js';

const $ = selector => document.querySelector(selector);
const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');

// ===== Page chrome: floating top bar, late CTA, reveals, rotating hero line =====
const heroCta = $('#hero-cta');
function updateTopbar() { document.body.classList.toggle('is-float', scrollY > 12); }
addEventListener('scroll', updateTopbar, { passive: true });
updateTopbar();

if ('IntersectionObserver' in window) {
  new IntersectionObserver(([entry]) => {
    document.body.classList.toggle('is-past-cta', !entry.isIntersecting && entry.boundingClientRect.top < 0);
  }).observe(heroCta);
  const reveals = new IntersectionObserver(entries => entries.forEach(entry => {
    if (!entry.isIntersecting) return;
    entry.target.classList.add('is-in');
    reveals.unobserve(entry.target);
  }), { rootMargin: '0px 0px -8% 0px' });
  document.querySelectorAll('.reveal').forEach(element => reveals.observe(element));
} else {
  document.querySelectorAll('.reveal').forEach(element => element.classList.add('is-in'));
}

const turnLines = [...document.querySelectorAll('.turn-line')];
let turnIndex = 0;
setInterval(() => {
  if (reduceMotion.matches || document.hidden) return;
  const current = turnLines[turnIndex];
  turnIndex = (turnIndex + 1) % turnLines.length;
  const next = turnLines[turnIndex];
  current.classList.replace('is-active', 'is-leaving');
  current.setAttribute('aria-hidden', 'true');
  next.classList.remove('is-leaving');
  next.classList.add('is-active');
  next.removeAttribute('aria-hidden');
  setTimeout(() => current.classList.remove('is-leaving'), 800);
}, 3600);

// ===== Panel shape, like Settings → Appearance =====
const shapeButtons = document.querySelectorAll('[data-shape-choice]');
shapeButtons.forEach(button => button.addEventListener('click', () => {
  document.body.dataset.shape = button.dataset.shapeChoice;
  shapeButtons.forEach(other => other.setAttribute('aria-pressed', String(other === button)));
}));

// ===== Waveforms, drawn like RecordingTrace and PlaybackTrace =====
const RED = 'rgb(255, 51, 77)', BLUE = 'rgb(87, 184, 255)', DIM = 'rgb(51, 82, 107)';
const EXAMPLE_RECORDING = [0.68, 0.32, 0.26, 0.37, 0.14, 0.6, 0.81, 0.11, 0.04, 0.07, 0.14, 0.1, 0.34, 0.76, 0.44, 0.17, 0.28, 0.58];
const EXAMPLE_PLAYBACK = [0.31, 0.52, 0.70, 0.82, 0.58, 0.33, 0.45, 0.19, 0.24, 0.08, 0.06, 0.29, 0.45, 0.62, 0.82, 0.68, 0.92, 0.41,
  0.48, 0.13, 0.07, 0.32, 0.50, 0.71, 0.91, 0.73, 0.52, 0.36, 0.22, 0.14, 0.28, 0.44, 0.29, 0.18, 0.08];

function context(canvas) {
  const ratio = devicePixelRatio || 1;
  const { width, height } = canvas.getBoundingClientRect();
  const w = width || canvas.width, h = height || canvas.height;
  if (canvas.width !== Math.round(w * ratio)) { canvas.width = Math.round(w * ratio); canvas.height = Math.round(h * ratio); }
  const ctx = canvas.getContext('2d');
  ctx.setTransform(ratio, 0, 0, ratio, 0, 0);
  ctx.clearRect(0, 0, w, h);
  return { ctx, w, h };
}

// Newest sample sits at the centre playhead; older ones scroll left, 3 px apart.
function drawRecording(canvas, levels) {
  const { ctx, w, h } = context(canvas);
  ctx.beginPath();
  [...levels].reverse().forEach((level, index) => {
    const x = w / 2 - 1 - index * 3;
    if (x <= 1) return;
    const height = Math.max(1, Math.min(1, level) * (h - 10));
    ctx.moveTo(x, (h - height) / 2);
    ctx.lineTo(x, (h + height) / 2);
  });
  ctx.strokeStyle = RED; ctx.lineWidth = 1.2; ctx.stroke();
}

function drawPlayback(canvas, peaks, progress, showHead = true) {
  const { ctx, w, h } = context(canvas);
  const gutter = 6, width = w - gutter * 2, position = gutter + progress * width;
  const bars = color => {
    ctx.beginPath();
    peaks.forEach((peak, index) => {
      const x = gutter + (index + 0.5) * width / peaks.length;
      const height = Math.max(1, peak * (h - 18));
      ctx.moveTo(x, (h - height) / 2);
      ctx.lineTo(x, (h + height) / 2);
    });
    ctx.strokeStyle = color; ctx.lineWidth = 1.25; ctx.lineCap = 'round'; ctx.stroke();
  };
  if (!peaks.length) return;
  bars(DIM);
  ctx.save(); ctx.beginPath(); ctx.rect(0, 0, position, h); ctx.clip(); bars(BLUE); ctx.restore();
  if (!showHead) return;
  ctx.fillStyle = ctx.strokeStyle = BLUE;
  ctx.shadowColor = 'rgba(87, 184, 255, 0.32)'; ctx.shadowBlur = 4;
  ctx.fillRect(position - 0.5, 0, 1, h);
  [0, h].forEach(y => { ctx.beginPath(); ctx.arc(position, y, 2.5, 0, Math.PI * 2); ctx.fill(); });
  ctx.shadowBlur = 0;
}

function drawExamples() {
  document.querySelectorAll('canvas[data-example]').forEach(canvas => {
    if (canvas.dataset.example === 'playback') drawPlayback(canvas, EXAMPLE_PLAYBACK, 0.35);
    else drawRecording(canvas, EXAMPLE_RECORDING);
  });
}

// ===== Live demo =====
const preview = $('#voice-preview');
const button = $('#try-demo');
const clearButton = $('#clear-demo');
const playButton = $('#play-demo');
const replayButton = $('#replay-demo');
const closeButton = $('#close-demo');
const panelRecord = $('#panel-record');
const panelDiscard = $('#panel-discard');
const recordingTitle = $('#recording-title');
const recordingTrace = $('#recording-trace');
const playbackTrace = $('#playback-trace');
const playbackTitle = $('#playback-title');
const playbackTime = $('#playback-time');
const playbackTotal = $('#playback-total');
const time = $('.demo-time');
const status = $('#demo-status');
const progressBar = $('.play-track');
const pillLabel = $('#demo-pill-label');
const instruction = $('#voice-instruction');

const labels = {
  idle: 'Record your voice', requesting: 'Cancel', recording: 'Stop & listen',
  processing: 'Finishing…', playing: 'Record again', paused: 'Record again',
  ready: 'Record again', error: 'Try again', unsupported: 'Recording unavailable'
};
const pills = {
  idle: 'Live demo', requesting: 'Waiting for microphone', recording: 'Recording', processing: 'Finishing',
  playing: 'Playing back', paused: 'Paused', ready: 'Your take', error: 'Something went wrong', unsupported: 'Not supported here'
};
const instructions = {
  idle: 'A thought. A sentence. A little better the next time.',
  requesting: 'Your microphone. Only with your permission.',
  recording: 'Go on. Say something. Press again to hear it back.',
  processing: 'A moment for your voice.',
  playing: 'Sound familiar? That’s you.',
  paused: 'Take your time. Your voice is right here.',
  ready: 'A little clearer. Try it once more?',
  error: 'Let’s try that again.',
  unsupported: 'A little practice, right on your Mac.'
};
const clock = seconds => `${String(Math.floor(seconds / 60)).padStart(2, '0')}:${String(seconds % 60).padStart(2, '0')}`;
const setText = (element, text) => { if (element.textContent !== text) element.textContent = text; };

// The app reads peaks from the finished file; here we keep the meter levels of the take.
let takeLevels = [], lastElapsed = -1, peaks = [], takeSeconds = 0, previousState = 'idle';
function peaksFrom(levels, count = 35) {
  if (!levels.length) return [];
  const buckets = Math.min(count, levels.length);
  const raw = Array.from({ length: buckets }, (_, index) => {
    const start = Math.floor(index * levels.length / buckets), end = Math.max(start + 1, Math.floor((index + 1) * levels.length / buckets));
    return Math.max(...levels.slice(start, end));
  });
  const reference = Math.max(0.025, ...raw);
  return raw.map(peak => Math.sqrt(peak / reference));
}

function render({ state, message, elapsed, progress, levels, hasClip }) {
  preview.dataset.state = state;
  document.body.dataset.demo = state;
  if (state === 'requesting' || (state === 'recording' && previousState !== 'recording')) { takeLevels = []; lastElapsed = -1; }
  if (state === 'recording' && elapsed !== lastElapsed) { takeLevels.push(levels[levels.length - 1]); lastElapsed = elapsed; }
  if (previousState === 'recording' && state !== 'recording') { peaks = peaksFrom(takeLevels); takeSeconds = Math.round(elapsed); }
  if (!hasClip && state !== 'recording' && state !== 'processing') { peaks = []; takeSeconds = 0; }
  previousState = state;

  setText(button, labels[state]);
  button.disabled = state === 'processing' || state === 'unsupported';
  button.setAttribute('aria-pressed', String(state === 'recording'));
  clearButton.hidden = !hasClip && state !== 'recording';
  setText(clearButton, state === 'recording' ? 'Discard take' : 'Clear recording');
  setText(pillLabel, pills[state]);
  setText(instruction, instructions[state]);
  setText(status, message);

  // Recording panel
  const recording = state === 'recording';
  const remaining = Math.max(0, (demo?.maxDuration ?? 30000) / 1000 - elapsed);
  const countdown = recording && remaining <= 10;
  setText(recordingTitle, state === 'requesting' ? 'Starting…' : state === 'processing' ? 'Finishing…' : recording ? 'Recording' : 'Ready');
  setText(time, (countdown ? '−' : '') + clock(countdown ? Math.ceil(remaining) : Math.floor(elapsed)));
  time.classList.toggle('is-countdown', countdown);
  time.setAttribute('aria-label', countdown ? 'Time remaining' : 'Elapsed time');
  panelDiscard.hidden = !recording;
  panelRecord.disabled = state === 'processing' || state === 'unsupported';
  const recordFace = recording ? ['#i-stop', 'Stop & Listen'] : state === 'requesting' ? ['#i-close', 'Cancel'] : ['#i-mic', 'Record'];
  if (panelRecord.dataset.face !== recordFace[1]) {
    panelRecord.dataset.face = recordFace[1];
    panelRecord.querySelector('use').setAttribute('href', recordFace[0]);
    panelRecord.querySelector('span').textContent = recordFace[1];
  }
  drawRecording(recordingTrace, recording || state === 'processing' ? levels : []);

  // Playback panel
  preview.classList.toggle('has-clip', hasClip);
  playButton.disabled = replayButton.disabled = !hasClip;
  const playing = state === 'playing';
  playButton.setAttribute('aria-label', playing ? 'Pause recording' : 'Play recording');
  playButton.querySelector('use').setAttribute('href', playing ? '#i-pause' : '#i-play');
  setText(playbackTitle, playing ? 'Playback' : progress >= 1 ? 'Finished' : state === 'paused' ? 'Paused' : 'Ready');
  setText(playbackTime, clock(Math.floor(progress * takeSeconds)));
  setText(playbackTotal, `/ ${clock(takeSeconds)}`);
  progressBar.setAttribute('aria-valuenow', String(Math.round(progress * 100)));
  drawPlayback(playbackTrace, peaks, progress, hasClip);
}

// VoiceDemo renders once from its constructor, before `demo` is assigned.
let demo;
demo = new VoiceDemo({ onChange: render });
function primaryAction() {
  if (demo.state === 'requesting') demo.cancel('Preview cancelled. Dismiss any open permission prompt, then try again.');
  else if (demo.state === 'recording') demo.stop();
  else void demo.start();
}
button.addEventListener('click', primaryAction);
panelRecord.addEventListener('click', primaryAction);
clearButton.addEventListener('click', () => demo.cancel());
panelDiscard.addEventListener('click', () => demo.cancel());
closeButton.addEventListener('click', () => demo.cancel());
playButton.addEventListener('click', () => {
  if (demo.state === 'playing') demo.pause();
  else void demo.play();
});
replayButton.addEventListener('click', () => { void demo.play(true); });

function leavePreview() {
  if (demo.state !== 'idle' && demo.state !== 'unsupported') demo.cancel('Preview cleared when you left the tab. Press record to try again.');
}
document.addEventListener('visibilitychange', () => { if (document.hidden) leavePreview(); });
addEventListener('pagehide', leavePreview);

document.querySelectorAll('a[href="#install-note"]').forEach(link => link.addEventListener('click', () => { $('#install-note').open = true; }));
function openLinkedNote() { if (location.hash === '#install-note') $('#install-note').open = true; }
addEventListener('hashchange', openLinkedNote);
openLinkedNote();

drawExamples();
addEventListener('resize', drawExamples);
