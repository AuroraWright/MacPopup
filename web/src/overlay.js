// The overlay page: a texthooker-ui style text box plus Yomitan-style popups, on a transparent
// page covering the whole display. The host polls the mouse and calls window.__macpopupPointer,
// and makes the window click-through everywhere except the rects reported via setHitRects.
import { mdiAccountVoice, mdiClipboardOffOutline, mdiClipboardTextOutline, mdiCog, mdiConnection, mdiDeleteSweep, mdiEyeOff, mdiHook, mdiPause, mdiPlay, mdiTextRecognition } from '@mdi/js';
import { log, nativeCall } from './lib/native.js';
import { logDebug, logEvent } from './lib/debug-log.js';
import { getPopupPosition } from './lib/popup-position.js';
import { matchScanInput, preventRightClickSelection, scanButtons } from './lib/scan-inputs.js';
import { getTextSourceFromPoint, searchTextSource, setHighlight, textSourceAt, useHighlightBoxes } from './lib/scanner.js';
import { HighlightBoxes, showHighlight } from './lib/highlight-boxes.js';
import { correctWithText, decodeLines, joinLines, letterCount, lineText, ocrCharOf, paragraphBreaks, renderLines, replaceInLines, wrappedReach } from './lib/ocr-layer.js';
import { applyReplacements, applyReplacementsMapped } from './lib/replacements.js';
import { isInLanguage } from './lib/languages.js';
import { maxWebsocketUrls, popupHotkeyActions } from './lib/settings-defaults.js';
import { cursorAt } from './lib/cursor.js';
import { clearChildren } from './lib/dom.js';
import { Tooltip } from './lib/tooltip.js';
import { getSettings, loadSettings, onSettingsChanged, resolveTheme, saveSettings } from './lib/settings.js';
import { ankiCardFormats, kanjiEntries, termEntries, tokenize, YomitanAPITimeout } from './lib/yomitan-api.js';
import { refreshYomitanProfile, watchYomitanProfile, yomitanProfileAsked } from './lib/yomitan-profile.js';
import { convertHiraganaToKatakana, convertKatakanaToHiragana } from '../../vendor/yomitan/ext/js/language/ja/japanese.js';
import { convertToRomaji } from '../../vendor/yomitan/ext/js/language/ja/japanese-wanakana.js';

const $ = (selector) => document.querySelector(selector);
const box = $('#box');
const boxButtons = $('#box-buttons');
const tooltip = new Tooltip(document);
const linesElement = $('#lines');
const highlightBoxes = [new HighlightBoxes(linesElement, $('#box-highlights')), new HighlightBoxes($('#ocr-text'), $('#ocr-highlights'))];
useHighlightBoxes(...highlightBoxes);

function icon(path, size = 20) {
	return `<svg viewBox="0 0 24 24" width="${size}" height="${size}" fill="currentColor"><path d="${path}"/></svg>`;
}

function rectToArray(rect) {
	return [rect.left, rect.top, rect.width, rect.height];
}

function rectContains(rect, x, y) {
	return x >= rect.left && x < rect.right && y >= rect.top && y < rect.bottom;
}

// Hit rects

let hitRectsScheduled = false;

function reportHitRects() {
	if (hitRectsScheduled) return;
	hitRectsScheduled = true;
	requestAnimationFrame(() => {
		hitRectsScheduled = false;
		const rects = [];
		if (!box.hidden) rects.push(rectToArray(box.getBoundingClientRect()));
		if (buttonsShown()) rects.push(rectToArray(boxButtons.getBoundingClientRect()));
		for (const popup of popupManager.visiblePopups()) rects.push(rectToArray(popup.iframe.getBoundingClientRect()));
		nativeCall('setHitRects', { rects }).catch(() => {});
	});
}

// Drawing: while the page draws nothing, the host keeps its panel transparent (see OverlayController.setDrawing).

let drawing = null;
let drawingRequest = Promise.resolve();
let drawingTimer = null;

/** Whether the page draws anything: the text box, a popup (or one about to show), a highlight, a toast, a tooltip or
 * the OCR overlay's boxes. */
function drawsSomething() {
	return !box.hidden || popupManager.showing > 0 || popupManager.visiblePopups().length > 0
		|| !!document.querySelector('.highlight-boxes > *, #ocr-toast:not([hidden]), .macpopup-tooltip:not([hidden]), #ocr-layer.show-boxes:not([hidden])');
}

/**
 * Tells the host when the page starts drawing something, and a second after it last drew anything (moving from word to
 * word closes a popup and opens the next). Resolves once the host shows what's drawn.
 */
function updateDrawing() {
	clearTimeout(drawingTimer);
	if (drawsSomething()) return setDrawing(true);
	if (drawing !== false) {
		drawingTimer = setTimeout(() => {
			if (!drawsSomething()) void setDrawing(false);
		}, 1000);
	}
	return drawingRequest;
}

function setDrawing(value) {
	if (drawing !== value) {
		drawing = value;
		drawingRequest = nativeCall('setDrawing', { drawing: value }).catch(() => {});
	}
	return drawingRequest;
}

// Toast

let toastTimer = null;

function showToast(message) {
	logEvent('message shown', { message });
	const toast = getSettings().ocrMode ? $('#ocr-toast') : $('#toast');
	toast.textContent = message;
	toast.hidden = false;
	clearTimeout(toastTimer);
	toastTimer = setTimeout(() => (toast.hidden = true), 4000);
}

// From the host, e.g. about recording sentence audio (SentenceAudio.swift).
window.__macpopupToast = showToast;

// Lines (same processing as texthooker-ui's App.svelte)

const state = {
	lines: [],
	lineTextCounts: new Map(),
	paused: false,
	nextId: 1,
	// The line shown for the last OCR line the host noted (see noteLine in AppDelegate.swift), or null when that line
	// wasn't shown (e.g. left out as a duplicate) or isn't the last.
	ocrLine: null,
	// The box line of the last transcribed line ("Read text from audio"), which may grow.
	transcriptLine: null,
	// A speech recognition model is loading (see ModelsLoading in SpeechRecognizer.swift), or the one chosen couldn't
	// be loaded (e.g. its models aren't loaded in Settings).
	audioLoading: false,
	audioUnavailable: false,
	iinaTranscribing: false,
	renderKey: '',
	// The order and writing direction the lines are laid out in, which settings can have changed since.
	lineLayout: { reverseLineOrder: false, displayVertical: false },
};

// "Show words as they're heard" (see setLiveLine).
const live = {
	// Each stretch's line, oldest first: {element, text}.
	lines: new Map(),
	// Changes to lines a popup's word is in (or the word being looked up), made once the popups close: id → text, or
	// null to remove it.
	held: new Map(),
};

function formatLineText(text, preserveWhitespace) {
	return preserveWhitespace ? text : text.replace(/\s+/g, ' ');
}

// `replaced`: the text replacements are applied already.
function transformLine(text, replaced = false) {
	const settings = getSettings();
	let line = replaced ? text : applyReplacements(text, settings.replacements);
	if (settings.removeAllWhitespace) line = line.replace(/\s/gm, '').trim();
	if (settings.filterNonCJKLines && !isInLanguage(line, settings.language)) line = '';
	if (!line) return undefined;
	if (settings.preventGlobalDuplicate) {
		if ((state.lineTextCounts.get(line) ?? 0) > 0) return undefined;
	} else if (settings.preventLastDuplicate && state.lines.length) {
		if (state.lines.slice(-settings.preventLastDuplicate).some((l) => l.text === line)) return undefined;
	}
	return line;
}

function countLine(text, delta) {
	const count = (state.lineTextCounts.get(text) ?? 0) + delta;
	if (count > 0) state.lineTextCounts.set(text, count);
	else state.lineTextCounts.delete(text);
}

function isScrolledToEnd() {
	const settings = state.lineLayout;
	const el = linesElement;
	if (settings.displayVertical) {
		return settings.reverseLineOrder ? el.scrollLeft >= -2 : Math.abs(el.scrollLeft) + el.clientWidth >= el.scrollWidth - 2;
	}
	return settings.reverseLineOrder ? el.scrollTop <= 2 : el.scrollTop + el.clientHeight >= el.scrollHeight - 2;
}

function scrollToEnd() {
	const settings = getSettings();
	const el = linesElement;
	if (settings.displayVertical) {
		el.scrollLeft = settings.reverseLineOrder ? 0 : -el.scrollWidth;
	} else {
		el.scrollTop = settings.reverseLineOrder ? 0 : el.scrollHeight;
	}
}

/**
 * A line as cards added from it see it (see lineOf): the host's id for it once it's noted (see noteLine in
 * AppDelegate.swift), or null, and for a WebSocket line from a video player, the player's part of the message.
 * @typedef {{id: ?number, player: ?object}} ShownLine
 */

/** The most lines the text box keeps: Maximum lines kept, where 0 is the most (SavedLines.maxKept in the app). */
const MAX_KEPT_LINES = 1000;

/**
 * Drops the oldest lines past Maximum lines kept. With 0 (texthooker-ui's "unlimited") it keeps MAX_KEPT_LINES, but
 * "Skip all duplicate lines" still remembers the ones dropped, as it would with them all kept.
 */
function trimLines(settings = getSettings()) {
	const most = settings.maxLines > 0 ? Math.min(settings.maxLines, MAX_KEPT_LINES) : MAX_KEPT_LINES;
	while (state.lines.length > most) removeLine(state.lines[0], settings.maxLines > 0);
}

/**
 * Whether the host's ids for lines are used: for cards, for where the controller starts in the OCR overlay (see
 * firstOcrIndex), or for the text box's lines read with OCR.
 */
function notesLines(settings = getSettings()) {
	return !!settings.ankiEnabled || readsOcr(settings);
}

/**
 * Notes OCR's settled reading of the dialogue, read `age` seconds ago, as the host's lines (see noteLine in
 * AppDelegate.swift), for Anki Audio and Screenshot. Rows matching earlier WebSocket lines (still on screen, e.g. on a
 * page of lines) are left out: they were noted when they arrived, and noting them again would make them a new line.
 * The other rows' characters then get the lines they're in (rows matched with a WebSocket line keep that line), for
 * the cards added from them. With `toBox` ("Read text from OCR"), the reading also goes to the text box: as a new line,
 * as the last OCR line that grew, or not at all if it's there already. In the Floating Window, the reading has the text
 * replacements, as the box's other lines do, before it's matched with them; the OCR overlay's is the text as read.
 */
function noteOcrReading(dialogue, age, toBox) {
	const settings = getSettings();
	const lines = withoutNextIcon(dialogue.filter((line) => !(line.match > 0)));
	if (lines.length === 0 || !notesLines(settings)) return;
	const replaces = !settings.ocrMode;
	const replaced = replaces ? replaceInLines(lines, settings.replacements) : { text: joinLines(lines), lines };
	const rows = replaced.lines.map(lineText);
	// Each letter's box (see ShownLines.sameLetters).
	const letters = replaced.lines.flatMap((line) => line.chars.flatMap((char) =>
		[...char.text].filter(isLetter).map(() => [char.x, char.y, char.width, char.height])));
	nativeCall('line', { text: replaced.text, age, ocr: true, rows, letters, breaks: paragraphBreaks(lines, ocr.reach ?? undefined) })
		.catch(() => ({}))
		.then((result) => {
			setLines(replaced.lines, result?.segments ?? []);
			if (replaced.lines !== lines) carryLines(replaced.lines, lines);
			if (!toBox || state.paused || !getSettings().floatingWindowOCR) return;
			const line = { id: result?.id ?? null, player: null };
			if (result?.replace) {
				removeOcrLine();
				state.ocrLine = pushLine(result.replace, { line, replaced: replaces }) ?? null;
			} else if (result?.add) {
				state.ocrLine = pushLine(result.add, { line, replaced: replaces }) ?? null;
			}
		});
}

/**
 * Gives the reading's characters the lines setLines gave the replaced rows' characters made from them (see
 * replaceInLines); one a replacement removed is in the line of the character before it.
 */
function carryLines(replacedRows, rows) {
	const lines = new Map();
	for (const char of replacedRows.flatMap((row) => row.chars)) {
		if (!lines.has(char.source)) lines.set(char.source, char.line);
	}
	let line = null;
	for (const char of rows.flatMap((row) => row.chars)) {
		if (lines.has(char)) line = lines.get(char);
		char.line = line;
	}
}

/**
 * Gives the characters of a reading's rows the lines (ShownLine) they're in, except in rows matched with a WebSocket
 * line. `segments` are where each line starts, as [id, row, offset in the row's text], in order.
 */
function setLines(rows, segments) {
	let next = 0;
	let line = null;
	rows.forEach((row, index) => {
		let offset = 0;
		for (const char of row.chars) {
			while (next < segments.length && (segments[next][1] < index || (segments[next][1] === index && segments[next][2] <= offset))) {
				line = { id: segments[next++][0], player: null };
			}
			if (!row.matched) char.line = line;
			offset += char.text.length;
		}
	});
}

/** Whether a character is part of the words: not punctuation, a symbol or whitespace (as OCRText.isLetter). */
function isLetter(char) {
	return !/[\p{P}\p{S}\s]/u.test(char);
}

/**
 * The dialogue's rows without the symbols at the end, which are the page's "next" icon (read as ▷ or ■, and often
 * blinking) rather than part of the text.
 */
function withoutNextIcon(lines) {
	const last = lines.at(-1);
	if (!last) return lines;
	const chars = [...last.chars];
	while (chars.length > 0 && /^[\s\p{So}\p{Sm}]*$/u.test(chars.at(-1).text)) chars.pop();
	if (chars.length === 0) return withoutNextIcon(lines.slice(0, -1));
	return chars.length === last.chars.length ? lines : [...lines.slice(0, -1), { ...last, chars }];
}

/** Learns from a settled reading how far the dialogue's rows reach before wrapping (see wrappedReach). */
function learnReach(dialogue, message) {
	const settings = getSettings();
	const key = JSON.stringify([settings.ocrWindow, settings.ocrRegions?.[0] ?? null, message.width, message.height]);
	const reach = wrappedReach(dialogue, ocr.reach?.key === key ? ocr.reach : undefined);
	ocr.reach = { key, horizontal: reach.horizontal, vertical: reach.vertical };
}

/** Whether OCR reads the window, for the overlay or for the Floating Window's "Read text from OCR". */
function readsOcr(settings = getSettings()) {
	return !!settings.ocrMode || !!settings.floatingWindowOCR;
}

/**
 * Adds a line from a WebSocket, the clipboard or transcribed audio, with `player` for one from a video player, and
 * `age`, how many seconds ago its voice started, for a transcribed one. It's added to the text box once the host noted
 * it (see noteLine in AppDelegate.swift), which also gives it its id. With "Read text from OCR", if OCR already added
 * the same line, this one takes its place. Returns the line (ShownLine), whose id comes later.
 */
// `shown`: called with the line shown (or null when the box left it out); `paused`: called instead when the box is
// paused; `transcribed`: from "Read text from audio".
function addLine(rawText, player = null, age = 0, { shown = null, replaces = null, paused = null, transcribed = false } = {}) {
	const line = { id: null, player };
	if (state.paused) paused?.();
	if (state.paused || typeof rawText !== 'string') return line;
	const settings = getSettings();
	const text = applyReplacements(rawText, settings.replacements);
	// A grown transcript line takes the place of the box's last line, if that's still the line it grew from (once the
	// new one is added: the box may leave it out, see transformLine, and then the old one stays).
	const push = () => {
		const replaced = replaces && state.lines.at(-1) === replaces ? replaces : null;
		const pushed = pushLine(rawText, { line });
		if (pushed && replaced) removeLine(replaced);
		shown?.(pushed ?? replaced ?? null);
	};
	// Lines the box leaves out as not in the language (e.g. a hook's other text) aren't taken as the game's.
	if (!notesLines(settings) || (settings.filterNonCJKLines && !isInLanguage(text, settings.language))) {
		push();
		return line;
	}
	// The host replaces its line too, by id, if it's also still its last.
	const replacesId = replaces && state.lines.at(-1) === replaces ? replaces.shown?.id : null;
	void nativeCall('line', { text, age, transcribed, replaces: replacesId ?? undefined })
		.catch(() => ({}))
		.then((result) => {
			line.id = result?.id ?? null;
			if (state.paused) return paused?.();
			if (result?.replacesOCR) removeOcrLine();
			state.ocrLine = null;
			push();
		});
	return line;
}

/** Removes the line shown for the host's last OCR line, which is being replaced, if it's still the box's last. */
function removeOcrLine() {
	if (state.ocrLine && state.lines.at(-1) === state.ocrLine) removeLine(state.ocrLine);
}

/**
 * Adds a line to the text box, and returns it (undefined when it's left out, see transformLine). `line` is the line
 * as cards see it (ShownLine); `replaced`: the text replacements are applied already.
 */
function pushLine(rawText, { line: shown = null, replaced = false } = {}) {
	const text = transformLine(rawText, replaced);
	if (text === undefined) return;
	const settings = getSettings();
	const atEnd = isScrolledToEnd();

	const previous = state.lines[state.lines.length - 1];
	if (settings.mergeEqualLineStarts && previous && text.startsWith(previous.text)) {
		removeLine(previous);
	}

	const line = { id: `${state.nextId++}`, shown, text, time: Date.now(), tokens: null, element: null, tokenizing: new AbortController() };
	state.lines.push(line);
	countLine(text, 1);
	trimLines(settings);
	sendLines();

	// Not while the box is hidden by the OCR overlay: it would play when the box is shown again.
	line.element = createLineElement(line, animatesLines(settings) && !box.hidden);
	// Before the live lines (see live), which come last.
	const liveElements = [...live.lines.values()].map((shown) => shown.element);
	if (settings.reverseLineOrder) {
		if (liveElements.length > 0) liveElements[0].after(line.element);
		else linesElement.prepend(line.element);
	} else if (liveElements.length > 0) {
		liveElements[0].before(line.element);
	} else {
		linesElement.append(line.element);
	}
	if (atEnd) scrollToEnd();
	void tokenizeLine(line);
	return line;
}

/**
 * Whether new lines slide in: not while transcribed lines show their words as they're heard, whose lines take the place
 * of what's already shown.
 */
function animatesLines(settings) {
	return !!settings.enableLineAnimation && !(settings.floatingWindowAudio && settings.transcriptionLive && hearsLive(settings));
}

// Whether the model chosen gives words as they're heard (SpeechModel.hearsLive: not Whisper's).
function hearsLive(settings) {
	return !['whisper', 'animeWhisper'].includes(settings.transcriptionModel ?? 'soda');
}

/** Removes a line from the text box, and from what "Skip all duplicate lines" remembers unless `forget` is false. */
function removeLine(line, forget = true) {
	const index = state.lines.indexOf(line);
	if (index < 0) return;
	state.lines.splice(index, 1);
	if (forget) countLine(line.text, -1);
	line.element?.remove();
	line.tokenizing.abort();
	linesInView.delete(line);
	unwatchLine(line.element);
	sendLines();
}

function clearLines() {
	for (const line of state.lines) line.tokenizing.abort();
	nearView.disconnect();
	linesInView.clear();
	state.lines = [];
	state.ocrLine = null;
	state.lineTextCounts.clear();
	clearChildren(linesElement);
	live.lines.clear();
	live.held.clear();
	popupManager.closeAll();
	sendLines();
}

let sendingLines = false;

/**
 * Tells the host the lines shown (SavedLines.swift), for Export and "Keep lines after quitting": once for all the
 * changes made together (e.g. a line added and the oldest removed).
 */
function sendLines() {
	if (sendingLines) return;
	sendingLines = true;
	setTimeout(() => {
		sendingLines = false;
		nativeCall('lines', { lines: state.lines.map(({ text, time }) => ({ text, time })) }).catch(() => {});
	});
}

/**
 * Puts `saved` lines ({text, time}, oldest first) before the box's lines: those shown before the page (or the app)
 * started again (see SavedLines.swift), or imported. They're shown as they were, without replacements or duplicate
 * checks again, and cards from them have no line (whose sentence audio and screenshot are gone).
 */
function prependLines(saved) {
	const lines = saved.filter((line) => typeof line?.text === 'string' && line.text).map(({ text, time }) => (
		{ id: `${state.nextId++}`, shown: null, text, time: time ?? Date.now(), tokens: null, element: null, tokenizing: new AbortController(), waitsForView: true }
	));
	if (lines.length === 0) return;
	state.lines.unshift(...lines);
	for (const line of lines) countLine(line.text, 1);
	trimLines();
	rerenderLines();
	scrollToEnd();
	sendLines();
}

// Lines prepended (see prependLines) are tokenized once they come near the box's view (within a box's size of it), one
// at a time, newest first: thousands of them would keep Yomitan busy for minutes, for furigana on lines nobody scrolls
// back to, and a new line's would wait behind them. Lookups don't need the tokens.
const waitingLines = new WeakMap();
const linesInView = new Set();
let tokenizingInView = false;
const nearView = new IntersectionObserver((entries) => {
	for (const { target, isIntersecting } of entries) {
		const line = waitingLines.get(target);
		if (line && isIntersecting) linesInView.add(line);
		else if (line) linesInView.delete(line);
	}
	void tokenizeInView();
}, { root: linesElement, rootMargin: '100%' });

/** Watches the element of a line waiting for the view (see nearView). */
function watchLine(line) {
	if (!line.waitsForView || !line.element) return;
	waitingLines.set(line.element, line);
	nearView.observe(line.element);
}

/** Stops watching a line's element (it's gone, replaced, or the line's tokenized). */
function unwatchLine(element) {
	if (!element) return;
	nearView.unobserve(element);
	waitingLines.delete(element);
}

async function tokenizeInView() {
	if (tokenizingInView) return;
	tokenizingInView = true;
	while (linesInView.size > 0) {
		const line = [...linesInView].reduce((a, b) => (Number(b.id) > Number(a.id) ? b : a));
		linesInView.delete(line);
		line.waitsForView = false;
		unwatchLine(line.element);
		if (!line.tokenizing.signal.aborted) await tokenizeLine(line);
	}
	tokenizingInView = false;
}

// From the host: the box's lines replaced by imported ones (Settings → Import), or cleared (Reset All).
window.__macpopupSetLines = (lines) => {
	clearLines();
	prependLines(lines);
};

async function tokenizeLine(line, retry = true) {
	const displayText = formatLineText(line.text, getSettings().preserveWhitespace);
	try {
		const result = await tokenize(displayText, line.tokenizing.signal);
		const tokens = result?.content ?? [];
		// Only use the tokens if they cover the text exactly; otherwise keep point scanning.
		if (tokens.flat().map((segment) => segment.text).join('') !== displayText) return;
		line.tokens = tokens;
		if (!line.element?.isConnected) return;
		// Furigana make the line taller: a box at its end stays there, to keep showing new lines.
		const atEnd = isScrolledToEnd();
		const element = createLineElement(line, false);
		line.element.replaceWith(element);
		line.element = element;
		if (atEnd) scrollToEnd();
	} catch (e) {
		if (line.tokenizing.signal.aborted) return;
		// Yomitan keeps working on a request it didn't answer in time, and keeps what it found in its parse cache, so
		// asking once more is quick.
		if (retry && e instanceof YomitanAPITimeout) return tokenizeLine(line, false);
		log('Tokenize failed', e);
	}
}

/** Furigana in the reading mode set (Yomitan's parsing.readingMode, as its QueryParser._convertReading). */
function convertReading(reading, mode) {
	switch (mode) {
		case 'hiragana':
			return convertKatakanaToHiragana(reading);
		case 'katakana':
			return convertHiraganaToKatakana(reading);
		case 'romaji':
			return convertToRomaji(reading);
		case 'none':
			return '';
		default:
			// 'dictionary-reading': as the tokenizer has it.
			return reading;
	}
}

/** Whether `text` is only punctuation, symbols and spaces. */
function isPunctuation(text) {
	return /^[\p{P}\p{S}\s]+$/u.test(text);
}

function createLineElement(line, animate) {
	const settings = getSettings();
	const p = document.createElement('p');
	p.dataset.lineId = line.id;
	p.className = 'cursor-default border-2 border-transparent';
	const vertical = settings.displayVertical;
	p.classList.add(vertical ? 'py-2' : 'px-2');
	if (vertical) {
		p.style.paddingLeft = `${settings.linePadding}px`;
		p.style.paddingRight = `${settings.linePadding}px`;
	} else {
		p.style.paddingTop = `${settings.linePadding}px`;
		p.style.paddingBottom = `${settings.linePadding}px`;
	}
	if (settings.preserveWhitespace) p.classList.add('whitespace-pre-wrap');
	if (settings.showLinePoints) p.classList.add('show-bullet');
	if (animate) {
		p.classList.add(vertical ? 'line-enter-vertical' : 'line-enter');
		// Otherwise it plays again whenever the box is shown again after the OCR overlay (hiding it cancels the animation).
		const done = () => p.classList.remove('line-enter', 'line-enter-vertical');
		p.addEventListener('animationend', done, { once: true });
		p.addEventListener('animationcancel', done, { once: true });
	}

	if (line.tokens) {
		let offset = 0;
		for (const segments of line.tokens) {
			const span = document.createElement('span');
			span.className = 'token';
			span.dataset.start = `${offset}`;
			// Yomitan's "Term spacing".
			if (settings.termSpacing) span.style.marginInlineEnd = '0.2em';
			for (const { text, reading } of segments) {
				// Not on punctuation: the tokenizer gives "。" the reading "まる", for example.
				const furigana = settings.showFurigana && reading && !isPunctuation(text) ? convertReading(reading, settings.furiganaReadingMode) : '';
				if (furigana) {
					const ruby = document.createElement('ruby');
					const rt = document.createElement('rt');
					rt.textContent = furigana;
					ruby.append(text, rt);
					span.append(ruby);
				} else {
					span.append(text);
				}
				offset += text.length;
			}
			p.append(span);
		}
	} else {
		p.textContent = formatLineText(line.text, settings.preserveWhitespace);
	}
	return p;
}

function rerenderLines() {
	const settings = getSettings();
	state.lineLayout = { reverseLineOrder: settings.reverseLineOrder, displayVertical: settings.displayVertical };
	clearChildren(linesElement);
	const ordered = settings.reverseLineOrder ? [...state.lines].reverse() : state.lines;
	for (const line of ordered) {
		const previous = line.element;
		line.element = createLineElement(line, false);
		linesElement.append(line.element);
		unwatchLine(previous);
		watchLine(line);
	}
	// The live lines (see live) after them, kept as they are.
	for (const { element } of live.lines.values()) {
		if (settings.reverseLineOrder) linesElement.prepend(element);
		else linesElement.append(element);
	}
}

// WebSockets (same message format as texthooker-ui: raw text, or JSON with a `sentence` key). A video player's
// lines (iina-plugin/) also have a `player` key, with their timing and file. The text hooks' helper (TextHooks.swift)
// is one too, with its token as the subprotocol (`protocol`), which reconnects as long as it's there.

class SocketConnection {
	constructor(url, { protocol = null, name = null, iconPath = mdiConnection } = {}) {
		this.url = url;
		this.protocol = protocol;
		// What it's called in messages and its icon's tooltip, and its icon (a hook for text hooks').
		this.name = name;
		this.iconPath = iconPath;
		this.socket = null;
		this.state = -1;
		this.closeRequested = false;
		this.wasConnected = false;
		this.retryTimer = null;
		// Reconnecting by itself after the connection closed: the icon stays as it is meanwhile rather than flash
		// between connecting and not connected at each try.
		this.retrying = false;
		this.element = document.createElement('div');
		this.element.setAttribute('role', 'button');
		this.element.className = 'mx-1 header-button';
		this.element.addEventListener('click', () => this.toggle());
		this.render();
	}

	connect(retrying = false) {
		if (this.socket && this.socket.readyState < 2) return;
		clearTimeout(this.retryTimer);
		this.retryTimer = null;
		this.closeRequested = false;
		this.retrying = retrying;
		this.setState(0);
		try {
			const socket = this.protocol ? new WebSocket(this.url, [this.protocol]) : new WebSocket(this.url);
			socket.binaryType = 'arraybuffer';
			socket.onopen = () => {
				this.wasConnected = true;
				this.subscribed = false;
				this.setState(1);
				this.subscribe();
			};
			socket.onclose = () => this.onClose(socket);
			socket.onmessage = (event) => this.onMessage(event);
			this.socket = socket;
		} catch (_) {
			this.setState(3);
		}
	}

	/**
	 * Asks for what IINA's players play (MacPopup's IINA plugin; other servers ignore it), for transcribing a video
	 * without subtitles from its file (VideoTranscriber.swift), once that's wanted.
	 */
	subscribe() {
		if (this.subscribed || this.socket?.readyState !== 1 || !wantsPlayerStatus()) return;
		this.subscribed = true;
		this.socket.send(JSON.stringify({ subscribe: 'playing' }));
	}

	disconnect() {
		this.closeRequested = true;
		clearTimeout(this.retryTimer);
		if (this.socket && this.socket.readyState < 2) this.socket.close(1000, 'User Request');
		this.setState(3);
	}

	destroy() {
		this.disconnect();
		this.element.remove();
	}

	toggle() {
		if (this.state === 1 || this.state === 0) this.disconnect();
		else this.connect();
	}

	onClose(socket) {
		if (socket !== this.socket) return;
		const settings = getSettings();
		const reconnects = this === hooksSocket || matchesWebsocketLines(settings) || settings.continuousReconnect;
		if (!this.closeRequested && settings.showConnectionErrors && (this.wasConnected || !reconnects)) {
			showToast(this.wasConnected ? `Lost connection to ${this.name ?? this.url}` : `Unable to connect to ${this.name ?? this.url}`);
		}
		this.wasConnected = false;
		this.setState(3);
		if (!this.closeRequested && reconnects) {
			this.retryTimer = setTimeout(() => this.connect(true), 1000);
		}
	}

	onMessage(event) {
		// IINA's plugin WebSocket server sends text as binary messages.
		const data = typeof event.data === 'string' ? event.data : new TextDecoder().decode(event.data);
		let line = data;
		let message = null;
		try {
			message = JSON.parse(data);
			line = message?.sentence || data;
		} catch (_) {
			// Plain text
		}
		// The text hooks' state, for the app (TextHooks.swift), not a line.
		if (message?.hooks && typeof message.hooks === 'object') return;
		// What an IINA player plays (see subscribe), not a line.
		if (message?.playing && typeof message.playing === 'object') {
			if (wantsPlayerStatus()) nativeCall('iinaPlayer', { ...message.playing, socket: this.url }).catch(() => {});
			return;
		}
		// With the socket's URL: the line's video or audio may have to be requested from the player through it
		// (MediaClip.swift).
		const player = typeof message?.player?.line === 'string' ? { ...message.player, socket: this.url } : null;
		ocrWebsocketLine(line, addLine(line, player));
	}

	setState(value) {
		this.state = value;
		this.render();
		updateOcrWebsocket();
		reportConnectedSockets();
	}

	render() {
		const el = this.element;
		let address = this.url;
		try {
			address = new URL(this.url).host;
		} catch (_) {
			// Shown as given
		}
		el.title = this.name ?? `WebSocket ${address}`;
		if (this.state === 0 && !this.retrying) {
			el.innerHTML = '<span class="animate-ping relative inline-flex rounded-full h-3 w-3 mx-1 bg-primary"></span>';
			el.classList.remove('text-red-500', 'text-green-700');
		} else {
			el.innerHTML = icon(this.iconPath);
			el.classList.toggle('text-green-700', this.state === 1);
			el.classList.toggle('text-red-500', this.state !== 1);
		}
	}
}

const sockets = new Map();
/** The text hooks' WebSocket (see window.__macpopupHooks), apart from Settings → WebSockets'. */
let hooksSocket = null;

/** Settings → WebSockets' and the text hooks'. */
function allSockets() {
	return hooksSocket ? [...sockets.values(), hooksSocket] : [...sockets.values()];
}

/**
 * The text hooks' helper is running, with its WebSocket for the hooked game's lines (`config`: {url, protocol}), or
 * not (null). Its connection is shown like the others, but not on the menu bar icon, which has a line of its own for
 * hooks.
 */
window.__macpopupHooks = (config) => {
	if (hooksSocket && (!config || config.url !== hooksSocket.url || config.protocol !== hooksSocket.protocol)) {
		hooksSocket.destroy();
		hooksSocket = null;
	}
	if (config && !hooksSocket) {
		hooksSocket = new SocketConnection(config.url, { protocol: config.protocol, name: 'Text hooks', iconPath: mdiHook });
		hooksSocket.connect();
	}
	syncSockets();
	updateOcrWebsocket();
};

/** Settings → IINA Integration → "Transcribe videos without subtitles". */
function wantsPlayerStatus() {
	return getSettings().iinaTranscribe !== false;
}


/**
 * Whether OCR's readings are matched with WebSocket lines (in the OCR overlay or with "Read text from OCR"). WebSockets
 * then always reconnect, since the readings depend on their lines, and the window is read when a line arrives.
 */
function matchesWebsocketLines(settings) {
	return readsOcr(settings) && !!settings.ocrUseWebsocket;
}

let connectedUrls = '';

/** Shows on the menu bar icon whether a WebSocket is connected. */
function reportConnectedSockets() {
	const connected = [...sockets.values()].filter((socket) => socket.state === 1).map((socket) => socket.url);
	if (connected.join('\n') === connectedUrls) return;
	connectedUrls = connected.join('\n');
	nativeCall('websockets', { connected }).catch(() => {});
}

function syncSockets() {
	// The first ones, as Settings → WebSockets keeps, whatever an import or older version saved.
	const urls = getSettings().websocketUrls.filter((url) => url.trim().length > 0).slice(0, maxWebsocketUrls);
	for (const [url, socket] of sockets) {
		if (!urls.includes(url)) {
			socket.destroy();
			sockets.delete(url);
		}
	}
	const container = $('#socket-icons');
	const settings = getSettings();
	for (const url of urls) {
		let socket = sockets.get(url);
		if (!socket) {
			socket = new SocketConnection(url);
			sockets.set(url, socket);
			socket.connect();
		}
		socket.render();
		socket.subscribe();
		container.append(socket.element);
	}
	if (hooksSocket) {
		hooksSocket.render();
		container.append(hooksSocket.element);
	}
	// Not connected and not about to retry (e.g. disconnected by hand in the Floating Window). Only in the OCR
	// overlay, which hides the buttons for reconnecting.
	if (settings.ocrMode && matchesWebsocketLines(settings)) {
		for (const socket of allSockets()) {
			if (socket.state === 3 && socket.retryTimer === null) socket.connect();
		}
	}
	reportConnectedSockets();
}

// Box geometry

function defaultBoxRect() {
	const width = Math.min(900, window.innerWidth - 40);
	const height = 170;
	return { x: Math.round((window.innerWidth - width) / 2), y: window.innerHeight - height - 80, width, height };
}

/** The box's narrowest: its buttons above it fit (4 px in from its right edge, see placeBoxButtons, and 4 from its left). */
function minBoxWidth() {
	return Math.max(120, boxButtons.offsetWidth + 8);
}

function clampBoxRect(rect) {
	const width = Math.min(Math.max(rect.width, minBoxWidth()), window.innerWidth);
	const height = Math.min(Math.max(rect.height, 60), window.innerHeight);
	const x = Math.min(Math.max(rect.x, 0), window.innerWidth - width);
	const y = Math.min(Math.max(rect.y, 0), window.innerHeight - height);
	return { x, y, width, height };
}

function applyBoxRect(rect) {
	const { x, y, width, height } = clampBoxRect(rect);
	Object.assign(box.style, { left: `${x}px`, top: `${y}px`, width: `${width}px`, height: `${height}px` });
	placeBoxButtons();
	reportHitRects();
}

/** Puts the box's buttons above its top right corner, overlapping its edge, or inside its top without room above. */
function placeBoxButtons() {
	const rect = box.getBoundingClientRect();
	const height = boxButtons.offsetHeight;
	const overlap = 4;
	boxButtons.style.top = `${rect.top >= height - overlap ? rect.top - height + overlap : rect.top + 2}px`;
	boxButtons.style.right = `${window.innerWidth - rect.right + 4}px`;
}

/** Whether the box's buttons are shown (with the header, while the box or they are hovered or the box is dragged). */
function buttonsShown() {
	return !box.hidden && (box.classList.contains('hovered') || box.classList.contains('dragging'));
}

function currentBoxRect() {
	const rect = box.getBoundingClientRect();
	return { x: rect.left, y: rect.top, width: rect.width, height: rect.height };
}

function setUpDrag(handle, onMove) {
	let start = null;
	handle.addEventListener('pointerdown', (e) => {
		if (e.button !== 0) return;
		e.preventDefault();
		handle.setPointerCapture(e.pointerId);
		start = { x: e.screenX, y: e.screenY, rect: currentBoxRect() };
		box.classList.add('dragging');
		popupManager.closeAll();
	});
	handle.addEventListener('pointermove', (e) => {
		if (start === null) return;
		applyBoxRect(onMove(start.rect, e.screenX - start.x, e.screenY - start.y));
	});
	const end = (e) => {
		if (start === null) return;
		start = null;
		handle.releasePointerCapture(e.pointerId);
		box.classList.remove('dragging');
		void saveSettings({ boxRect: clampBoxRect(currentBoxRect()) });
	};
	handle.addEventListener('pointerup', end);
	handle.addEventListener('pointercancel', end);
}

// Popups

function computeSiteTheme() {
	const color = getComputedStyle($('#box-background')).backgroundColor;
	const [r, g, b] = (color.match(/[\d.]+/g) ?? ['255', '255', '255']).map(Number);
	return r < 128 && g < 128 && b < 128 ? 'dark' : 'light';
}

class PopupManager {
	constructor() {
		this.popups = [];
		/** How many times each depth's popup was closed, so a show still waiting then doesn't open it afterwards. */
		this.closes = [];
		/** How many popups wait for the host to show what's drawn (see updateDrawing). */
		this.showing = 0;
		this.cardFormats = null;
		this.cardFormatsTime = 0;
	}

	visiblePopups() {
		return this.popups.filter((popup) => popup?.visible);
	}

	isVisible(depth) {
		return this.popups[depth]?.visible === true;
	}

	async get(depth) {
		let popup = this.popups[depth];
		if (!popup) {
			const iframe = document.createElement('iframe');
			iframe.className = 'yomitan-popup';
			iframe.setAttribute('scrolling', 'no');
			iframe.style.zIndex = `${2147483000 + depth}`;
			const loaded = new Promise((resolve) => iframe.addEventListener('load', resolve, { once: true }));
			iframe.src = '/popup.html';
			$('#popups').append(iframe);
			popup = { iframe, api: null, visible: false, size: null, depth };
			popup.ready = loaded.then(async () => {
				popup.api = iframe.contentWindow.macpopupPopup;
				await popup.api.ready;
				popup.api.configure({ depth });
				this.applySettingsTo(popup);
			});
			this.popups[depth] = popup;
		}
		await popup.ready;
		return popup;
	}

	applySettings() {
		for (const popup of this.popups) {
			if (popup?.api) this.applySettingsTo(popup);
		}
		this.cardFormats = null;
	}

	applySettingsTo(popup) {
		const settings = getSettings();
		const siteTheme = computeSiteTheme();
		const data = popup.iframe.dataset;
		data.theme = resolveTheme(settings.popupTheme, siteTheme);
		data.outerTheme = resolveTheme(settings.popupOuterTheme, siteTheme);
		data.siteTheme = siteTheme;
		data.themeRaw = settings.popupTheme;
		data.outerThemeRaw = settings.popupOuterTheme;
		data.popupDisplayMode = settings.popupDisplayMode;
		popup.api.applySettings(settings, { siteTheme });
	}

	getCardFormats() {
		if (this.cardFormats === null || Date.now() - this.cardFormatsTime > 10000) {
			this.cardFormatsTime = Date.now();
			this.cardFormats = ankiCardFormats().catch((e) => {
				this.cardFormats = null;
				throw e;
			});
		}
		return this.cardFormats;
	}

	/**
	 * @param {number} depth
	 * @param {object} content
	 * @param {{left: number, top: number, right: number, bottom: number}[]} sourceRects Relative to the overlay page.
	 */
	async show(depth, content, sourceRects, verticalText = false) {
		this.closeAbove(depth);
		const closes = this.closes[depth] ?? 0;
		// The Yomitan profile's display options, read again in the background. Until the API was first asked for them,
		// a popup waits a moment for them, instead of changing look once they come.
		const profile = refreshYomitanProfile();
		if (!yomitanProfileAsked()) await Promise.race([profile, new Promise((resolve) => setTimeout(resolve, 1000))]);
		const popup = await this.get(depth);
		const settings = getSettings();
		const scale = settings.popupScalingFactor;
		const frameWidth = popup.size?.width ?? settings.popupWidth * scale;
		const frameHeight = popup.size?.height ?? settings.popupHeight * scale;
		// Popups stay below the menu bar. Shown once the host shows what the page draws.
		this.showing++;
		let menuBarHeight;
		try {
			[menuBarHeight] = await Promise.all([nativeCall('menuBarHeight').catch(() => 0), updateDrawing()]);
		} finally {
			this.showing--;
		}
		if ((this.closes[depth] ?? 0) !== closes) {
			void updateDrawing();
			return;
		}
		const viewport = { left: 0, top: menuBarHeight, right: window.innerWidth, bottom: window.innerHeight };
		const position = getPopupPosition(sourceRects, verticalText, viewport, { frameWidth, frameHeight, scale }, settings);

		const { iframe } = popup;
		iframe.dataset.after = `${position.after}`;
		iframe.dataset.below = `${position.below}`;
		Object.assign(iframe.style, {
			left: `${position.left}px`,
			top: `${position.top}px`,
			width: `${position.width}px`,
			height: `${position.height}px`,
		});
		popup.sourceRects = sourceRects;
		logEvent('popup shown', { depth, lookup: content?.type, query: content?.query, entries: content?.dictionaryEntries?.length });
		const contentPromise = popup.api.setContent(content, 'clear');
		iframe.style.visibility = 'visible';
		popup.visible = true;
		reportHitRects();
		updateHotkeys();
		await contentPromise;
	}

	/** Shows a nested popup for a lookup made inside the popup at `parentDepth`. */
	showFromPopup(depth, content, rects, parentDepth) {
		const parent = this.popups[parentDepth];
		if (!parent?.visible) return;
		const frameRect = parent.iframe.getBoundingClientRect();
		const dx = frameRect.left + parent.iframe.clientLeft;
		const dy = frameRect.top + parent.iframe.clientTop;
		const sourceRects = rects.map(({ left, top, right, bottom }) => ({ left: left + dx, top: top + dy, right: right + dx, bottom: bottom + dy }));
		void this.show(depth, content, sourceRects);
	}

	/**
	 * A screenshot of the popup at `depth`, without the popups above it, which are hidden meanwhile (see the
	 * "screenshot" command in NativeBridge.swift for `options`). For a card added from a popup inside it.
	 */
	snapshot(depth, options) {
		// One at a time, so one doesn't show the popups another one hid.
		const take = async () => {
			const popup = this.popups[depth];
			if (!popup?.visible) throw new Error('The popup was closed');
			const { left, top, width, height } = popup.iframe.getBoundingClientRect();
			const above = this.popups.slice(depth + 1).filter((other) => other?.visible);
			for (const other of above) other.iframe.style.visibility = 'hidden';
			try {
				return await nativeCall('screenshot', { ...options, rect: [left, top, width, height] });
			} finally {
				for (const other of above) {
					if (other.visible) other.iframe.style.visibility = 'visible';
				}
			}
		};
		const snapshot = (this.snapshotting ?? Promise.resolve()).then(take, take);
		this.snapshotting = snapshot.catch(() => {});
		return snapshot;
	}

	hide(depth) {
		this.closes[depth] = (this.closes[depth] ?? 0) + 1;
		const popup = this.popups[depth];
		if (!popup?.visible) return;
		logEvent('popup closed', { depth });
		popup.visible = false;
		popup.iframe.style.visibility = '';
		void updateDrawing();
		popup.api?.stopAudio();
		popup.api?.closeMenus();
		popup.api?.clearScan();
		popup.api?.stopRendering();
		popup.api?.setPointerHover(null, null);
		updateHotkeys();
		if (depth === 0) {
			// Hovering the word again opens it again. A scan that's scheduled or being looked up is
			// for where the cursor is now (auto-hide fires after it left the old word), so it goes on.
			if (!scan.pending) scan.source = null;
			setHighlight(null);
			applyDeferredOcr();
			applyHeldLive();
		} else {
			this.popups[depth - 1]?.api?.clearScan();
		}
	}

	closeAbove(depth) {
		for (let i = this.popups.length - 1; i > depth; --i) this.hide(i);
		reportHitRects();
	}

	close(depth) {
		for (let i = this.popups.length - 1; i >= depth; --i) this.hide(i);
		reportHitRects();
	}

	closeAll() {
		this.close(0);
	}

	/** Topmost visible popup at a point, with the point relative to its document. */
	hitTest(x, y) {
		for (let depth = this.popups.length - 1; depth >= 0; --depth) {
			const popup = this.popups[depth];
			if (!popup?.visible) continue;
			const rect = popup.iframe.getBoundingClientRect();
			if (rectContains(rect, x, y)) {
				return { popup, x: x - rect.left - popup.iframe.clientLeft, y: y - rect.top - popup.iframe.clientTop };
			}
		}
		return null;
	}

	getSize(depth) {
		const rect = this.popups[depth].iframe.getBoundingClientRect();
		return { width: rect.width, height: rect.height };
	}

	resize(depth, width, height) {
		const popup = this.popups[depth];
		if (!popup) return;
		popup.size = { width: Math.max(width, 100), height: Math.max(height, 60) };
		popup.iframe.style.width = `${popup.size.width}px`;
		popup.iframe.style.height = `${popup.size.height}px`;
		reportHitRects();
	}
}

const popupManager = new PopupManager();

// Keyboard shortcuts (Yomitan's popup hotkeys). The host registers them as global hotkeys only while a
// popup shows, since the overlay never has keyboard focus; otherwise their keys go to the app as usual.
let activeHotkeys = [];
let registeredHotkeys = null;

function updateHotkeys() {
	const visible = popupManager.visiblePopups().length > 0;
	const hotkeys = visible ? popupHotkeys().filter(({ key }) => typeof key === 'string' && key !== '') : [];
	activeHotkeys = hotkeys;
	const combinations = hotkeys.map(({ key, modifiers }) => ({ key, modifiers: Array.isArray(modifiers) ? modifiers : [] }));
	updateGamepadHold();
	const json = JSON.stringify(combinations);
	if (json === registeredHotkeys) return;
	registeredHotkeys = json;
	nativeCall('setHotkeys', { hotkeys: combinations })
		.then((results) => {
			const failed = hotkeys.filter((_, i) => results?.[i] === false);
			if (failed.length > 0) log('Keyboard shortcuts in use elsewhere:', failed.map(({ key, modifiers }) => [...modifiers, key].join('+')).join(', '));
		})
		.catch(() => {});
}

window.__macpopupUpdateHotkeys = () => {
	registeredHotkeys = null;
	updateHotkeys();
};

window.__macpopupHotkey = (index) => {
	if (activeHotkeys[index]) runHotkey(activeHotkeys[index], 'keyboard');
};

/** Runs a popup shortcut's action, pressed on the keyboard or on a controller (`from`). */
function runHotkey(hotkey, from) {
	const argument = typeof hotkey.argument === 'string' ? hotkey.argument : '';
	logEvent('popup shortcut', { action: hotkey.action, argument, from, popups: popupManager.visiblePopups().length });
	// The popup on top gets it, as the focused popup would in Yomitan.
	popupManager.visiblePopups().at(-1)?.api?.runHotkey(hotkey.action, argument);
}

async function getDocumentTitle() {
	// With the OCR overlay, the app being read.
	const ocrWindow = getSettings().ocrMode && getSettings().ocrWindow;
	if (ocrWindow?.ownerName) return ocrWindow.ownerName;
	try {
		return await nativeCall('frontmostApp');
	} catch (_) {
		return '';
	}
}

// API used by popup frames.
window.macpopupOverlay = {
	getCardFormats: () => popupManager.getCardFormats(),
	closePopup: (depth) => popupManager.close(depth),
	closePopupsAbove: (depth) => popupManager.closeAbove(depth),
	showPopup: (depth, content, rects, parentDepth) => popupManager.showFromPopup(depth, content, rects, parentDepth),
	snapshotPopup: (depth, options) => popupManager.snapshot(depth, options),
	getPopupSize: (depth) => popupManager.getSize(depth),
	resizePopup: (depth, width, height) => popupManager.resize(depth, width, height),
	/** The text selected in the popup at `depth`, or in the text box for -1. */
	getSelectionText(depth) {
		const target = depth < 0 ? window : popupManager.popups[depth]?.iframe.contentWindow;
		return target?.getSelection()?.toString() ?? '';
	},
	async lookupText(text) {
		const { scanLength } = getSettings();
		const fullQuery = text.slice(0, scanLength);
		if (fullQuery.trim().length === 0) return null;
		const result = await termEntries(fullQuery);
		if (result.dictionaryEntries.length > 0) {
			return { type: 'term', dictionaryEntries: result.dictionaryEntries, query: fullQuery.slice(0, result.originalTextLength), fullQuery };
		}
		const character = String.fromCodePoint(fullQuery.codePointAt(0));
		const entries = await kanjiEntries(character);
		return entries.length > 0 ? { type: 'kanji', dictionaryEntries: entries, query: character, fullQuery } : null;
	},
};

// Scanning in the text box

const scan = {
	timer: null,
	source: null,
	token: 0,
	hideTimer: null,
	childHideTimer: null,
	overPopup: false,
	// Depth of the popup under the cursor, -1 when none.
	overDepth: -1,
	pending: false,
	// The scan's token from the start of its lookup until its popup is shown or nothing was found: its word's live line
	// stays as it is meanwhile, so the popup shows where the word is (see liveLineInUse).
	looking: null,
};

function clearMainScan() {
	clearTimeout(scan.timer);
	scan.source = null;
	scan.token++;
	setHighlight(null);
	endLooking(scan.looking);
}

/** The scan with `token` is done (see scan.looking). */
function endLooking(token) {
	if (token === null || token !== scan.looking) return;
	scan.looking = null;
	applyHeldLive();
}

function scanBox(x, y, mods) {
	const settings = getSettings();
	clearTimeout(scan.timer);
	const element = document.elementFromPoint(x, y);
	const line = element?.closest('#lines p[data-line-id]');
	const input = matchScanInput(settings.scanModifier, settings.scanInputs, mods);
	if (input === null) return;
	if (!line) {
		onSearchEmpty();
		return;
	}
	// From the character under the cursor, as Yomitan does, also in tokenized lines: the tokenizer can join
	// words (e.g. "それでも、好き"), so the token's start isn't always where a lookup should begin.
	const getSource = () => getTextSourceFromPoint(x, y);
	if (input.passive) {
		scan.timer = setTimeout(() => void scanSource(getSource(), settings.displayVertical, input), settings.scanDelay);
	} else {
		void scanSource(getSource(), settings.displayVertical, input);
	}
}

/**
 * Looks up `source` and shows its popup. Returns whether it found something (or it's the word shown already).
 * @param {{searchTerms: boolean, searchKanji: boolean}} [lookup] What the scan input looks up.
 * @param {{quiet?: boolean, delay?: number, onFound?: () => void}} [options] `quiet`: finding nothing changes nothing
 *   (the popup and its word stay), as when the controller steps over punctuation. `delay`: the word is highlighted at
 *   once, and its popup shows after this many milliseconds unless another lookup started meanwhile (the promise
 *   resolves without waiting for it). `onFound`: called once the word is found and highlighted, before its popup shows.
 */
async function scanSource(source, vertical = getSettings().displayVertical, lookup = undefined, { quiet = false, delay = 0, onFound } = {}) {
	if (!source) {
		if (!quiet) onSearchEmpty();
		return false;
	}
	if (scan.source !== null && (popupManager.isVisible(0) || scan.pending) && scan.source.hasSameStart(source)) {
		// The word that is shown or being looked up, e.g. when coming back from the popup.
		stopHideDelayed();
		return true;
	}
	const previous = scan.source;
	scan.source = source;
	const token = ++scan.token;
	scan.looking = token;
	let result;
	scan.pending = true;
	try {
		const [searchResult, documentTitle] = await Promise.all([searchTextSource(source, lookup), getDocumentTitle()]);
		result = searchResult && { ...searchResult, sentence: replacedSentence(source, searchResult.sentence), documentTitle, line: lineOf(source) };
	} catch (e) {
		log('Lookup failed', e);
		showToast(`Yomitan API: ${e.message ?? e}`);
		if (quiet && token === scan.token) scan.source = previous;
		endLooking(token);
		return false;
	} finally {
		if (token === scan.token) scan.pending = false;
	}
	if (token !== scan.token) return false;
	if (result === null) {
		if (quiet) scan.source = previous;
		else onSearchEmpty();
		endLooking(token);
		return false;
	}
	stopHideDelayed();
	setHighlight(source);
	onFound?.();
	const show = () => {
		const rects = [...source.getRects()].map(({ left, top, right, bottom }) => ({ left, top, right, bottom }));
		return popupManager.show(0, result, rects, vertical);
	};
	// Ended also when the popup couldn't be shown, or its line would keep holding back its words.
	if (delay > 0) {
		setTimeout(async () => {
			try {
				if (token === scan.token) await show();
			} finally {
				endLooking(token);
			}
		}, delay);
	} else {
		try {
			await show();
		} finally {
			endLooking(token);
		}
	}
	return true;
}

/**
 * The line `source` was scanned in, for the cards added from its popup: a function that returns it (ShownLine), or
 * null. It's looked up when a card is added, since lines get their ids once the host noted them. Null when the source
 * isn't in the text box or the OCR overlay's text.
 */
function lineOf(source) {
	const element = elementOf(source);
	const char = element?.closest('.ocr-char');
	if (char) {
		const ocrChar = ocrCharOf(char);
		return ocrChar && (() => ocrChar.line ?? null);
	}
	const boxElement = element?.closest('#lines p[data-line-id]');
	const boxLine = boxElement && state.lines.find((line) => line.id === boxElement.dataset.lineId);
	return boxLine?.shown ? () => boxLine.shown : null;
}

/** The element a text source starts in. */
function elementOf(source) {
	const node = source.range?.startContainer;
	return node?.nodeType === Node.ELEMENT_NODE ? node : node?.parentElement;
}

/**
 * The sentence of a word looked up in the OCR overlay with the text replacements, as the text box's lines have them,
 * for cards (the overlay shows the text as read). Not in rows matched with a WebSocket line: their text is that line's,
 * which has them already, also where the sentence reaches into such a row from another.
 */
function replacedSentence(source, sentence) {
	const element = elementOf(source);
	if (!element?.closest('.ocr-char') || element.closest('.ocr-matched') || typeof sentence?.text !== 'string') return sentence;
	const { replacements } = getSettings();
	const matched = matchedUnits(element.closest('.ocr-char'), sentence);
	let text = '';
	const sources = [];
	// Each run of the sentence from matched rows, or from other rows, the latter with the replacements.
	for (let start = 0, end; start < sentence.text.length; start = end) {
		for (end = start + 1; end < sentence.text.length && matched[end] === matched[start]; end++);
		const run = sentence.text.slice(start, end);
		const replaced = matched[start] ? { text: run, sources: [...Array(run.length).keys()] } : applyReplacementsMapped(run, replacements);
		text += replaced.text;
		sources.push(...[...replaced.sources].map((index) => start + index));
	}
	if (text === sentence.text) return sentence;
	// The word starts where the first of what's left of it, or after it, is, and ends where what's after it starts
	// (for the cloze, as a replacement in the word can change its length). Per length of the text an entry matched
	// (wordLengths[n - 1] for n units), as the entries match more or less of it.
	const at = (original) => {
		const index = sources.findIndex((source) => source >= original);
		return index < 0 ? text.length : index;
	};
	const offset = at(sentence.offset);
	const wordLengths = Array.from({ length: source.text().length }, (_, i) => at(sentence.offset + i + 1) - offset);
	return { ...sentence, text, offset, wordLengths };
}

/**
 * For each UTF-16 unit of Yomitan's `sentence` around the scanned character `char` (an .ocr-char), whether it's from a
 * row matched with a WebSocket line: the OCR text's characters are followed back and forth from `char` along the
 * sentence (what isn't one of them, e.g. the newline between paragraphs, isn't from such a row).
 */
function matchedUnits(char, sentence) {
	const { text, offset } = sentence;
	const matched = new Array(text.length).fill(false);
	const chars = [...$('#ocr-text').querySelectorAll('.ocr-char')];
	const at = chars.indexOf(char);
	if (at < 0) return matched;
	const mark = (span, from) => matched.fill(!!span.closest('.ocr-matched'), from, from + span.textContent.length);
	for (let k = at, i = offset; i < text.length; ) {
		const span = chars[k];
		if (span?.textContent && text.startsWith(span.textContent, i)) {
			mark(span, i);
			i += span.textContent.length;
			k++;
		} else {
			i++;
		}
	}
	for (let k = at - 1, i = offset; i > 0; ) {
		const span = chars[k];
		const length = span?.textContent.length ?? 0;
		if (length > 0 && i >= length && text.slice(i - length, i) === span.textContent) {
			mark(span, i - length);
			i -= length;
			k--;
		} else {
			i--;
		}
	}
	return matched;
}

// Popup hiding works like Yomitan's Frontend: "auto-hide results" hides the popup when a scan finds
// nothing, and "hide popup on cursor exit" hides it when the cursor leaves the popups. Moving from
// the scanned word into the popup therefore never hides it.

function hideDelayed(delay) {
	if (!popupManager.isVisible(0) || scan.hideTimer !== null) return;
	// The short minimum delay matches Yomitan's, which lets the cursor reach a popup first.
	scan.hideTimer = setTimeout(() => {
		scan.hideTimer = null;
		if (!scan.overPopup) popupManager.closeAll();
	}, 50 + delay);
}

function stopHideDelayed() {
	clearTimeout(scan.hideTimer);
	scan.hideTimer = null;
}

// Entering a popup hides its child popups, like Yomitan's Popup._onFrameMouseOver. A child that the
// cursor is over again when the delay ends stays open.
function hideChildrenDelayed(depth, delay) {
	clearTimeout(scan.childHideTimer);
	const hide = () => {
		scan.childHideTimer = null;
		if (scan.overDepth <= depth) popupManager.closeAbove(depth);
	};
	if (delay > 0) {
		scan.childHideTimer = setTimeout(hide, delay);
	} else {
		hide();
	}
}

function onSearchEmpty() {
	const settings = getSettings();
	if (settings.autoHideResults) hideDelayed(settings.hideDelay);
}

// The overlay only receives mouse events while the cursor is over the box or a popup, so WebKit never
// sees the cursor leave and :hover stays on. Hover effects use this class instead, from the polled
// cursor position.
let pointerHovered = [];

function setPointerHover(x, y) {
	const target = x === null ? null : document.elementFromPoint(x, y);
	const hovered = target ? [target.closest('.header-button'), target.closest('.show-bullet')].filter(Boolean) : [];
	for (const element of pointerHovered) {
		if (!hovered.includes(element)) element.classList.remove('pointer-hover');
	}
	for (const element of hovered) element.classList.add('pointer-hover');
	pointerHovered = hovered;
	// The box's titles (its header buttons, drag and resize handles).
	tooltip.update(x, y);
}

// The cursor the app shows over the box and popups (null: whatever the app below shows).
let shownCursor = null;

function setCursor(cursor) {
	if (cursor === shownCursor) return;
	shownCursor = cursor;
	nativeCall('setCursor', { cursor }).catch(() => {});
}

// `pressed` lists the held mouse buttons (see lib/scan-inputs.js).
// Words are looked up when the cursor moves, or when a scan key or button is pressed: not when only
// something else changes under a resting cursor (e.g. a click advancing a game's text). Without
// "Scan without mouse move", as in Yomitan, only a mouse button press does without moving.
let lastPointer = null;
let lastPressed = [];
let scanKeyHeld = false;
// The popup that has the pointer hover (see Popup.setPointerHover).
let pointerPopup = null;

window.__macpopupPointer = (x, y, shift, ctrl, alt, meta, pressed = []) => {
	const moved = lastPointer === null || x !== lastPointer.x || y !== lastPointer.y;
	const mods = { shift, ctrl, alt, meta, pressed };
	lastPointer = { x, y, mods };
	const lastPressedBefore = lastPressed;
	const buttonPressed = pressed.some((button) => !lastPressed.includes(button));
	// A skipped hover is looked up later only while the pointer stays where it was, and not after a click (which may
	// have advanced the game's text).
	if (moved || buttonPressed) ocr.skipped = null;
	lastPressed = pressed;
	const settings = getSettings();
	const input = matchScanInput(settings.scanModifier, settings.scanInputs, mods);
	const wasHeld = scanKeyHeld;
	scanKeyHeld = input !== null && !input.passive;
	const scansAtRest = settings.scanWithoutMousemove !== false || buttonPressed;
	const mayScan = moved || (scanKeyHeld && !wasHeld && scansAtRest);
	const hit = popupManager.hitTest(x, y);
	// The buttons above the box count as the box while they're shown.
	const overBox =
		!box.hidden && (rectContains(box.getBoundingClientRect(), x, y) || (buttonsShown() && rectContains(boxButtons.getBoundingClientRect(), x, y)));
	const ocrLine = !hit && !overBox ? ocrLineAt(x, y) : null;
	const wasShown = buttonsShown();
	box.classList.toggle('hovered', overBox && !hit);
	if (buttonsShown() !== wasShown) reportHitRects();
	setPointerHover(overBox && !hit ? x : null, y);
	if (pointerPopup !== null && pointerPopup !== hit?.popup) pointerPopup.api?.setPointerHover(null, null);
	pointerPopup = hit?.popup ?? null;
	const popupCursor = hit?.popup.api.setPointerHover(hit.x, hit.y);
	setCursor(hit ? popupCursor : overBox ? cursorAt(document, x, y) : null);
	if (hit) {
		clearTimeout(scan.timer);
		// The mouse's back and forward buttons go through the popup's history, as in Yomitan.
		if (!settings.preventBackForwardInPopups && buttonPressed) {
			if (pressed.includes('mouse3') && !lastPressedBefore.includes('mouse3')) hit.popup.api.navigate(-1);
			else if (pressed.includes('mouse4') && !lastPressedBefore.includes('mouse4')) hit.popup.api.navigate(1);
		}
		hit.popup.api.onPointer(hit.x, hit.y, mods, moved || scansAtRest);
	} else if (gamepad.focus) {
		// The controller has the text: the pointer leaves its word and popup alone.
		clearTimeout(scan.timer);
	} else if (overBox) {
		if (mayScan) scanBox(x, y, mods);
	} else if (ocrLine) {
		if (mayScan) scanOcr(x, y, mods, ocrLine);
	} else {
		clearTimeout(scan.timer);
		if (matchScanInput(settings.scanModifier, settings.scanInputs, mods) !== null) onSearchEmpty();
	}

	const overPopup = hit !== null;
	const overDepth = hit ? hit.popup.depth : -1;
	const enteredPopup = overDepth >= 0 && overDepth !== scan.overDepth;
	scan.overDepth = overDepth;
	if (overPopup) {
		stopHideDelayed();
	} else if (scan.overPopup && settings.hidePopupOnCursorExit && !gamepad.focus) {
		hideDelayed(settings.hidePopupOnCursorExitDelay);
	}
	if (enteredPopup && settings.hidePopupOnCursorExit && popupManager.isVisible(overDepth + 1)) {
		hideChildrenDelayed(overDepth, settings.hidePopupOnCursorExitDelay);
	}
	scan.overPopup = overPopup;
};

window.__macpopupOutsideClick = () => {
	ocr.skipped = null;
	popupManager.closeAll();
};
// Popups close when switching spaces, in the Floating Window too (the box shows on every space).
window.__macpopupSpaceChanged = () => {
	ocr.skipped = null;
	popupManager.closeAll();
};
// The pointer went to another display (the host sends no pointer events from there).
window.__macpopupPointerLeft = () => {
	lastPointer = null;
	ocr.skipped = null;
};

// Copied text, with "Read copied text from clipboard" (see ClipboardMonitor.swift).
window.__macpopupClipboard = (text) => {
	const max = getSettings().clipboardMaxLength;
	addLine(Number.isFinite(max) && max > 0 && text.length > max ? text.slice(0, max) : text);
};

// "Read text from audio" (AudioTranscriber.swift): a transcribed line, and how many seconds ago its voice started, or
// the last one grown (`grows`), which replaces it in the box when it's still the last line. `endsLive`: the stretch
// whose live line it replaces (see live), which goes also when the line isn't shown (the box is paused).
window.__macpopupTranscript = (text, age, grows = false, endsLive = null) => {
	const previous = grows ? state.transcriptLine : null;
	const endLive = () => {
		if (endsLive !== null) setLiveLine(endsLive, null);
	};
	addLine(text, null, age, {
		shown: (line) => {
			state.transcriptLine = line;
			endLive();
		},
		paused: endLive,
		replaces: previous,
		transcribed: true,
	});
};

// "Show words as they're heard": each stretch of speech's words so far, as a line after the box's lines until its
// text arrives. Not one of the box's lines (no card, duplicate check or line count sees it), by the host's id for the
// stretch: `text`, or null once it's gone.
window.__macpopupLive = (id, text) => setLiveLine(id, text);
// The live lines are gone (the audio's source or model changed).
window.__macpopupLiveClear = () => clearLiveLines();

function setLiveLine(id, text) {
	// No new words while the box is paused (its live lines still go).
	if (state.paused && text !== null) return;
	const shown = live.lines.get(id);
	if (shown && liveLineInUse(shown.element)) {
		live.held.set(id, text);
		return;
	}
	live.held.delete(id);
	if (text === null) {
		shown?.element.remove();
		live.lines.delete(id);
		return;
	}
	const settings = getSettings();
	let display = applyReplacements(text, settings.replacements);
	if (settings.removeAllWhitespace) display = display.replace(/\s/gm, '');
	if (shown?.text === display) return;
	const atEnd = isScrolledToEnd();
	const element = createLineElement({ id: `live-${id}`, text: display, tokens: null }, false);
	element.classList.add('live-line');
	if (shown) {
		shown.element.replaceWith(element);
	} else if (settings.reverseLineOrder) {
		linesElement.prepend(element);
	} else {
		linesElement.append(element);
	}
	live.lines.set(id, { element, text: display });
	if (atEnd) scrollToEnd();
}

/**
 * Whether an open popup's word, or the word being looked up, is in a live line's `element`: its text then waits for
 * the popups to close (or the lookup to find nothing).
 */
function liveLineInUse(element) {
	const range = scan.source?.range;
	return (popupManager.visiblePopups().length > 0 || scan.looking !== null) && !!range && element.contains(range.startContainer);
}

/** Makes the changes to live lines that waited for the popups to close (see live.held). */
function applyHeldLive() {
	const held = [...live.held];
	live.held.clear();
	for (const [id, text] of held) setLiveLine(id, text);
}

function clearLiveLines() {
	for (const { element } of live.lines.values()) element.remove();
	live.lines.clear();
	live.held.clear();
}

// OCR: the host reads another app's window with Live Text or another OCR engine
// (OCRController.swift) and sends the text here, where it's laid over the window invisibly
// (lib/ocr-layer.js) for scanning.

const ocr = {
	window: null,
	// The window can be read: not covered by other windows, off the displays or moving (OCRController's
	// isWindowAvailable). While it can't, the text read before stays, but isn't drawn with "Show OCR boxes", since it
	// would be drawn over what covers the window.
	available: true,
	// Another window is in front of the target under the cursor.
	covered: false,
	// The latest WebSocket line, matched against what's read, as {text, shown}: its text, and the line as cards see it
	// (ShownLine), for the rows matched with it. It's kept while OCR is off too, for the readings after switching to it.
	line: null,
	// The lines before it that may still be on screen, oldest first (at most "Previous WebSocket lines
	// to match"): games often add a line at a time to a page of them.
	earlierLines: [],
	// A new line arrived and the dialogue wasn't read since (readings while it's still changing don't count).
	awaitingLine: false,
	// The window is being read again: the text may be outdated, so it isn't scanned until the next reading.
	stale: false,
	// Whether the host was told that WebSocket lines are the cue to read the window.
	websocketConnected: null,
	key: null,
	size: null,
	// How far the dialogue's rows reach before wrapping, used to find where paragraphs end (see wrappedReach). Kept
	// with the window, area and size it was learned for.
	reach: null,
	// What replaces the text once the popups are closed ({clear: true}, or a reading's {lines, size, key}): a
	// reading with the popup's word still where it was, or of text that's still changing, waits, so the word's
	// highlight stays with the popup (a settled reading without it is shown at once). The text isn't scanned
	// meanwhile.
	deferred: null,
	// A reading of text that's still changing while the text shown is being hovered (see aimingAtOcrText): it's
	// shown once that ends, so that a word can be looked up in text that changes faster than a lookup takes (e.g. a
	// line that scrolls by). The text is still scanned meanwhile.
	held: null,
	heldTimer: null,
	// When the cursor last moved over the text's lines (Date.now()).
	hoveredAt: 0,
	// A hover over the text that wasn't looked up because the text was stale, as {x, y, at}: the word under the pointer
	// is looked up once the text shown is current, if the pointer is still there (see scanSkippedOcr). Not once a
	// reading waits for the popups to close (deferred): it's shown when they close, which isn't a hover.
	skipped: null,
	// Called with the next reading "as it is" (its message's `now`), or an error (see readOcrNow).
	onReading: [],
};

/**
 * Has the window read as it is now, without waiting for it to settle (the game is paused: see updateGamePause), and
 * returns once the reading is shown (or kept for when the popups close), or it can't be read.
 */
async function readOcrNow() {
	let done;
	let timer;
	const read = new Promise((resolve) => {
		done = () => resolve(true);
		ocr.onReading.push(done);
		// E.g. a cloud engine that takes too long.
		timer = setTimeout(() => resolve(false), 10000);
	});
	if (!(await nativeCall('ocr', { action: 'readNow' }).catch(() => false))) {
		ocr.onReading = ocr.onReading.filter((callback) => callback !== done);
		clearTimeout(timer);
		logEvent('reading as it is: not taken (no window to read)');
		return;
	}
	const taken = await read;
	clearTimeout(timer);
	if (!taken) logEvent('reading as it is: none within 10 s');
}

function readingDone() {
	const callbacks = ocr.onReading;
	ocr.onReading = [];
	for (const callback of callbacks) callback();
}

function setOcrWindow(message) {
	const layer = $('#ocr-layer');
	const wasShown = !layer.hidden;
	ocr.window = message.visible ? message : null;
	ocr.available = message.available !== false;
	showOcrBoxes();
	layer.hidden = !ocr.window || !getSettings().ocrMode;
	if (layer.hidden) {
		// E.g. the window is on another space now: its popups go with its text.
		if (wasShown) popupManager.closeAll();
		clearMainScan();
		return;
	}
	Object.assign(layer.style, { left: `${message.x}px`, top: `${message.y}px`, width: `${message.width}px`, height: `${message.height}px` });
	applyOcrScale();
}

/** The OCR text drawn ("Show OCR boxes", ocrShowBoxes) while the window can be read (see ocr.available). */
function showOcrBoxes() {
	$('#ocr-layer').classList.toggle('show-boxes', !!getSettings().ocrShowBoxes && ocr.available);
}

// The window was resized since it was read: scale the text with it until it's read again.
function applyOcrScale() {
	const text = $('#ocr-text');
	if (!ocr.window || !ocr.size) {
		text.style.transform = '';
		return;
	}
	const scaleX = ocr.window.width / ocr.size.width;
	const scaleY = ocr.window.height / ocr.size.height;
	text.style.transform = Math.abs(scaleX - 1) < 0.001 && Math.abs(scaleY - 1) < 0.001 ? '' : `scale(${scaleX}, ${scaleY})`;
}

function clearOcrText() {
	ocr.held = null;
	// The reading that follows decides whether the popup's word is still there.
	if (highlightedOcrChars()) {
		ocr.deferred = { clear: true };
		ocr.skipped = null;
		return;
	}
	ocr.deferred = null;
	ocr.stale = false;
	clearMainScan();
	clearChildren($('#ocr-text'));
}

/** Shows what was kept for when the popups closed (see ocr.deferred). */
function applyDeferredOcr() {
	const deferred = ocr.deferred;
	if (!deferred) return;
	ocr.deferred = null;
	logEvent(deferred.clear ? 'held-back clearing applied' : 'held-back reading shown');
	if (deferred.clear) clearOcrText();
	else renderOcrResult(deferred);
}

/**
 * The characters of the word shown in the popup (or being looked up) in the OCR text, as read (see decodeLines), while
 * a popup is open. Null otherwise.
 */
function highlightedOcrChars() {
	const range = scan.source?.range;
	const container = $('#ocr-text');
	if (popupManager.visiblePopups().length === 0 || !range || !container.contains(range.startContainer)) return null;
	const node = range.startContainer;
	const first = (node.nodeType === Node.ELEMENT_NODE ? node.childNodes[range.startOffset] ?? node : node.parentElement)?.closest?.('.ocr-char');
	if (!first) return null;
	// From the word's first character, as many as it has text (a character's text can be longer than one).
	const length = range.toString().length;
	const spans = [...container.querySelectorAll('.ocr-char')];
	const chars = [];
	let text = '';
	for (let i = spans.indexOf(first); i >= 0 && i < spans.length && text.length < length; i++) {
		const char = ocrCharOf(spans[i]);
		if (!char) return null;
		chars.push(char);
		text += char.text;
	}
	return chars.length > 0 ? chars : null;
}

/**
 * Whether `lines` (read at `size`) have `chars` (read at ocr.size) in a row, each at about the same place: within half
 * its size of where it was.
 */
function hasCharsInPlace(lines, size, chars) {
	const scaleX = ocr.size ? ocr.size.width / size.width : 1;
	const scaleY = ocr.size ? ocr.size.height / size.height : 1;
	const center = (char, sx = 1, sy = 1) => [(char.x + char.width / 2) * sx, (char.y + char.height / 2) * sy];
	const inPlace = (old, now) => {
		if (old.text !== now.text) return false;
		const [ox, oy] = center(old);
		const [nx, ny] = center(now, scaleX, scaleY);
		return Math.hypot(nx - ox, ny - oy) <= Math.max(old.width, old.height) / 2;
	};
	return lines.some((line) => line.chars.some((_, start) => chars.every((old, i) => line.chars[start + i] && inPlace(old, line.chars[start + i]))));
}

/**
 * Corrects the rest of the dialogue with the earlier lines (see ocr.earlierLines), latest first, each in
 * the text no later line matched. They were drawn completely before the latest line, so only a whole
 * line counts, with nothing missing at its end but punctuation (see isWholeMatch): a few of its words in
 * other text (e.g. a name it starts with) don't.
 *
 * Lines that don't match are kept: a reading can miss one for a moment (e.g. while the game dims the
 * page's earlier lines), and the next one shows it again.
 */
function correctWithEarlierLines(lines, minQuality, debug) {
	// At most "Previous WebSocket lines to match" (the setting may have been lowered since they were kept).
	const count = Math.max(0, getSettings().ocrEarlierLines);
	ocr.earlierLines = count > 0 ? ocr.earlierLines.slice(-count) : [];
	for (const [index, line] of [...ocr.earlierLines].reverse().entries()) {
		const result = correctWithText(lines, line.text, minQuality);
		const used = isWholeMatch(result, line.text, minQuality);
		if (used) lines = markMatch(result.lines, index + 1);
		debug?.push({ line: line.text, ...matchSummary(result), used });
	}
	return lines;
}

/**
 * Matches first the earlier lines (see ocr.earlierLines) that match `lines` better than the latest WebSocket line
 * does, as whole lines: an earlier line still on screen that the latest one only resembles (e.g. both start the same
 * way, and the latest is still being drawn) keeps its text. Returns the lines, and the latest line's match when no
 * earlier one went first (it's still to be matched otherwise).
 */
function matchBetterEarlierLines(lines, minQuality) {
	const latest = correctWithText(lines, ocr.line.text, minQuality);
	let matched = lines;
	for (const [index, line] of [...ocr.earlierLines].reverse().entries()) {
		const earlier = correctWithText(matched, line.text, minQuality);
		if (earlier.quality > latest.quality && isWholeMatch(earlier, line.text, minQuality)) {
			matched = markMatch(earlier.lines, index + 1);
		}
	}
	return { lines: matched, latest: matched === lines ? latest : null };
}

/**
 * Whether `result` (correctWithText's) matched all of an earlier `line`: nothing missing at its end but punctuation (a
 * thin dash or dots the engine didn't see), and not only a part.
 */
function isWholeMatch(result, line, minQuality) {
	const punctuation = [...(line.trimEnd().match(/[\p{P}\p{S}]+$/u)?.[0] ?? '')].length;
	return result.quality >= minQuality && result.missingEnd <= punctuation && !result.partial;
}

/** Notes on lines just matched with a WebSocket line how recent it is (`match`; see OcrLine). */
function markMatch(lines, match) {
	return lines.map((line) => (line.matched && line.match === undefined ? { ...line, match } : line));
}

/** What correctWithText found, for the debug log. */
function matchSummary(result) {
	return { quality: Math.round(result.quality * 1000) / 1000, missingEnd: result.missingEnd, partial: !!result.partial };
}

/** Why the shown text may not be offered (see controllerLines). */
function ocrTextState() {
	return {
		ocrMode: !!getSettings().ocrMode,
		stale: ocr.stale,
		covered: ocr.covered,
		hidden: $('#ocr-layer').hidden,
		lines: $('#ocr-text').querySelectorAll('.ocr-line').length,
	};
}

function showOcrResult(message) {
	const decoded = decodeLines(message.lines);
	// Only the first area is the dialogue: the WebSocket line is matched against it. A reading of
	// only the other areas (`dialogue` false) isn't the one a new line waits for, and leaves out the
	// previous dialogue meanwhile.
	const readsDialogue = message.dialogue ?? true;
	let dialogue = !readsDialogue && ocr.awaitingLine ? [] : decoded.filter((line) => line.area === 0);
	const others = decoded.filter((line) => line.area !== 0);
	// WebSocket lines count only while one is connected: otherwise the last line is no longer news, and the
	// readings are taken as they are, as with WebSocket lines off.
	const usesLine = ocr.line !== null && !!ocr.websocketConnected;
	const minQuality = getSettings().ocrMatchThreshold / 100;
	const debug = {
		type: 'reading',
		provisional: !!message.provisional,
		// The cloud engine that read the dialogue, if one did.
		cloud: message.cloud ?? null,
		dialogue: readsDialogue,
		awaitingLine: ocr.awaitingLine,
		size: [message.width, message.height],
		recognized: message.lines,
		removed: message.removed ?? [],
		// How long the reading's round waited for the text to change before it, and what ended the wait ("change",
		// "settle time" or "other"; see waitForChange in OCRController.swift), if it did.
		waited: message.waited ?? null,
		line: usesLine ? ocr.line.text : null,
		earlierLines: [],
	};
	// A reading while the text may still change (see settleAndRecognize in OCRController.swift) is taken
	// as the dialogue's when it matches the WebSocket line completely, new or not (e.g. the dialogue shown
	// again after a menu closed). Otherwise it's only shown, so that text that changes until it's gone (e.g.
	// it moves, or the game goes on by itself) can be hovered: the dialogue's reading is still the settled
	// one (for a new line, and Anki Audio's lines).
	let unsettled = !!message.provisional;
	// The reading matched with the WebSocket line, after the earlier lines that match it better.
	const first = usesLine ? matchBetterEarlierLines(dialogue, minQuality) : null;
	const lineResult = first && (first.latest ?? correctWithText(first.lines, ocr.line.text, minQuality));
	if (unsettled && readsDialogue && usesLine) {
		const result = lineResult;
		if (result.quality >= minQuality && result.missingEnd === 0) {
			unsettled = false;
			nativeCall('ocr', { action: 'accept' }).catch(() => {});
			// With a cloud engine, its reading of the dialogue is shown instead, once it answers.
			const cloud = getSettings().ocrCloudEngine;
			if (cloud && cloud !== 'none') {
				logDebug({ ...debug, match: matchSummary(result), outcome: 'taken, for the cloud engine' });
				return;
			}
		}
	}
	// Whether the WebSocket line is still being drawn, so the reading only has its start.
	let drawsLine = false;
	if (usesLine) {
		dialogue = first.lines;
		const result = lineResult;
		debug.match = matchSummary(result);
		const read = letterCount(dialogue.map(lineText).join(''));
		drawsLine = result.missingEnd > 0 && read > 0 && Math.round(result.quality * letterCount(ocr.line.text)) >= read;
		dialogue = correctWithEarlierLines(markMatch(result.lines, 0), minQuality, debug.earlierLines);
		// Rows matched with a WebSocket line are in that line.
		for (const line of dialogue.filter((line) => line.matched)) {
			const shown = (line.match === 0 ? ocr.line : ocr.earlierLines.at(-line.match))?.shown ?? null;
			for (const char of line.chars) char.line = shown;
		}
	}
	if (readsDialogue) {
		if (!unsettled) {
			ocr.awaitingLine = false;
			learnReach(dialogue, message);
		}
		// What's shown is what's on screen now (see ocr.stale).
		ocr.stale = false;
	}
	// Settled readings of the dialogue become the host's lines (see noteOcrReading). With "Read text from OCR", they
	// become text box lines too, like a text hooker's, unless they match a WebSocket line, since that line is in the
	// box already (the rest of such a reading is mostly a name or the game's buttons), or are of a WebSocket line that's
	// still being drawn.
	const notes = readsDialogue && !unsettled;
	const toBox = notes && !drawsLine && !dialogue.some((line) => line.matched);
	// In the Floating Window, nothing is drawn over the window.
	if (!getSettings().ocrMode) {
		if (notes) noteOcrReading(dialogue, message.roundAge, toBox);
		const shown = dialogue.map((line) => ({ text: lineText(line), area: line.area, matched: !!line.matched }));
		logDebug({ ...debug, shown, outcome: toBox ? 'for the text box' : notes ? 'noted' : 'not noted' });
		return;
	}
	// Outlined in red with Settings → General → Debug on.
	if (unsettled) dialogue = dialogue.map((line) => ({ ...line, provisional: true }));
	const lines = [...dialogue, ...others];
	const size = { width: message.width, height: message.height };
	const key = JSON.stringify([lines, size]);
	// Unchanged (e.g. read again after coming back from another space): keep the hovered word and
	// its highlight as they are.
	const shown = lines.map((line) => ({ text: lineText(line), area: line.area, matched: !!line.matched }));
	if (key === ocr.key && $('#ocr-text').childElementCount > 0) {
		ocr.deferred = null;
		ocr.held = null;
		logDebug({ ...debug, shown, outcome: 'unchanged' });
		scanSkippedOcr();
		return;
	}
	// On screen from now on, even if it's shown once the popups close (for Anki Audio and Screenshot).
	if (notes) noteOcrReading(dialogue, message.roundAge, toBox);
	// A popup's word stays highlighted while it's still there, and while the text is still changing (e.g. it
	// moves): the reading is shown once the popups close.
	const highlighted = highlightedOcrChars();
	if (highlighted && (unsettled || hasCharsInPlace(lines, size, highlighted))) {
		ocr.held = null;
		ocr.deferred = { lines, size, key };
		ocr.skipped = null;
		logDebug({ ...debug, shown, outcome: 'shown once the popups close' });
		return;
	}
	ocr.deferred = null;
	if (unsettled && aimingAtOcrText()) {
		logDebug({ ...debug, shown, outcome: 'shown once the hovering ends' });
		holdOcrResult({ lines, size, key });
		return;
	}
	logDebug({ ...debug, shown, outcome: unsettled ? 'shown while changing' : 'shown' });
	ocr.held = null;
	renderOcrResult({ lines, size, key });
}

/** Whether the text shown is being hovered: a word is being looked up, or the cursor just moved over a line. */
function aimingAtOcrText() {
	return scan.pending || Date.now() - ocr.hoveredAt < (Number(getSettings().scanDelay) || 0) + 100;
}

/** Shows `reading` once the hovering ends (see ocr.held), or once the popups close if one opened meanwhile. */
function holdOcrResult(reading) {
	ocr.held = reading;
	if (ocr.heldTimer) return;
	const retry = () => {
		ocr.heldTimer = null;
		const held = ocr.held;
		if (!held) return;
		if (aimingAtOcrText()) {
			ocr.heldTimer = setTimeout(retry, 50);
			return;
		}
		ocr.held = null;
		if (highlightedOcrChars()) {
			ocr.deferred = held;
			ocr.skipped = null;
			logEvent('held reading waits for the popups to close');
			return;
		}
		renderOcrResult(held);
	};
	ocr.heldTimer = setTimeout(retry, 50);
}

function renderOcrResult({ lines, size, key }) {
	ocr.key = key;
	ocr.size = size;
	const scanned = ocrScanPlace();
	renderLines($('#ocr-text'), lines);
	applyOcrScale();
	const kept = moveOcrScan(scanned);
	if (scanned) logEvent(kept ? `hovered word ${kept === 'moved' ? 'found where it moved' : 'kept'}` : 'hovered word gone', { place: scanned });
	if (!kept) clearMainScan();
	scanSkippedOcr();
}

/**
 * Where in the OCR text the word shown in the popup (or being looked up) is: for its start and end, the line's
 * index and text and the offset in it. Null when there's none.
 */
function ocrScanPlace() {
	const range = scan.source?.range;
	const container = $('#ocr-text');
	if (!range || !container.contains(range.startContainer)) return null;
	const lines = [...container.querySelectorAll('.ocr-line')];
	// A scan of the text's last characters can reach past it (into the layer's whitespace): it ends with the text.
	const word = document.createRange();
	word.setStart(range.startContainer, range.startOffset);
	if (container.contains(range.endContainer)) word.setEnd(range.endContainer, range.endOffset);
	else if (lines.length > 0) word.setEnd(lines.at(-1), lines.at(-1).childNodes.length);
	else return null;
	const point = (node, offset) => {
		const line = (node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement).closest('.ocr-line');
		const before = document.createRange();
		before.setStart(line, 0);
		before.setEnd(node, offset);
		return { index: lines.indexOf(line), text: line.textContent, offset: before.toString().length };
	};
	const rect = word.getBoundingClientRect();
	return { start: point(word.startContainer, word.startOffset), end: point(word.endContainer, word.endOffset), at: [rect.left, rect.top] };
}

/**
 * The text node and offset of character `offset` in an OCR line's element. A start (`isStart`) is at the beginning of
 * its character's node, an end at the end of the node before.
 */
function pointInLine(line, offset, isStart) {
	const walker = document.createTreeWalker(line, NodeFilter.SHOW_TEXT);
	let left = offset;
	for (let node = walker.nextNode(); node; node = walker.nextNode()) {
		if (left < node.length || (left === node.length && !isStart)) return { node, offset: left };
		left -= node.length;
	}
	return null;
}

/**
 * Moves the word shown in the popup (or being looked up) to the new OCR text where it has the same lines as at
 * `place` (see ocrScanPlace), e.g. read again after coming back from another space but a pixel off, so its
 * highlight stays with the popup. Returns whether it did.
 */
function moveOcrScan(place) {
	if (!place) return false;
	const lines = [...$('#ocr-text').querySelectorAll('.ocr-line')];
	// A start at the beginning of its character's text, as a scan has it (see Yomitan's hasSameStart).
	const find = ({ index, text, offset }, isStart) => {
		// The same line, or else the only one with that text.
		const same = lines.filter((line) => line.textContent === text);
		const line = lines[index]?.textContent === text ? lines[index] : same.length === 1 ? same[0] : null;
		return line ? pointInLine(line, offset, isStart) : null;
	};
	let start = find(place.start, true);
	let end = find(place.end, false);
	const moved = !start || !end;
	if (moved) [start, end] = findMovedWord(place, lines) ?? [];
	if (!start || !end) return false;
	const range = scan.source.range;
	range.setStart(start.node, start.offset);
	range.setEnd(end.node, end.offset);
	// A lookup still going on highlights it when it's done.
	if (!scan.pending) setHighlight(scan.source);
	return moved ? 'moved' : true;
}

/**
 * The word at `place` in lines whose text changed around it (e.g. it moved, and other characters came into view or
 * went out of it): the same word with the same character before or after it, nearest to where it was. Null when it
 * isn't there.
 */
function findMovedWord(place, lines) {
	const { start, end } = place;
	if (start.index !== end.index || start.text !== end.text) return null;
	const word = start.text.slice(start.offset, end.offset);
	const before = start.text[start.offset - 1];
	const after = start.text[end.offset];
	if (!word) return null;
	let best = null;
	for (const line of lines) {
		const text = line.textContent;
		for (let i = text.indexOf(word); i >= 0; i = text.indexOf(word, i + 1)) {
			const sameAround = (before === undefined && after === undefined) || (before !== undefined && text[i - 1] === before)
				|| (after !== undefined && text[i + word.length] === after);
			if (!sameAround) continue;
			const found = [pointInLine(line, i, true), pointInLine(line, i + word.length, false)];
			if (!found[0] || !found[1]) continue;
			const range = document.createRange();
			range.setStart(found[0].node, found[0].offset);
			range.setEnd(found[1].node, found[1].offset);
			const rect = range.getBoundingClientRect();
			const distance = Math.hypot(rect.left - place.at[0], rect.top - place.at[1]);
			if (!best || distance < best.distance) best = { found, distance };
		}
	}
	return best?.found ?? null;
}

window.__macpopupOcr = (message) => {
	switch (message.type) {
		case 'window':
			setOcrWindow(message);
			break;
		case 'covered':
			ocr.covered = message.value;
			break;
		case 'changing':
			// Don't offer the old text while the window changes. It's replaced once the window is read,
			// unless it's still the same.
			ocr.stale = true;
			break;
		case 'input': {
			// A click, key press, scroll or controller press that may have gone to the game, e.g. advancing its text. Not
			// a press of scan inputs' mouse buttons only (`buttons`): a game is taken not to use those.
			const settings = getSettings();
			const scanning = scanButtons(settings.scanModifier, settings.scanInputs);
			if (!(message.buttons?.length > 0 && message.buttons.every((button) => scanning.has(button)))) ocr.skipped = null;
			break;
		}
		case 'result':
			showOcrResult(message);
			// The reading "as it is" readOcrNow asked for (not one of a round that was under way, or of other areas).
			if (message.now) readingDone();
			break;
		case 'error':
			readingDone();
			log('OCR', message.message);
			showToast(message.message);
			break;
	}
};

// While WebSocket lines are used, the host reads the window when they arrive instead of watching it
// for changes all the time.
function updateOcrWebsocket() {
	const settings = getSettings();
	const connected = matchesWebsocketLines(settings) && !state.paused && allSockets().some((socket) => socket.state === 1);
	if (connected === ocr.websocketConnected) return;
	ocr.websocketConnected = connected;
	nativeCall('ocr', { action: 'websocket', connected }).catch(() => {});
}

function ocrLineText(rawText) {
	if (typeof rawText !== 'string') return null;
	const text = applyReplacements(rawText, getSettings().replacements);
	return text.trim() || null;
}

/** A WebSocket line arrived: OCR's readings are matched with it. `shown` is the line as cards see it (ShownLine). */
function ocrWebsocketLine(rawText, shown) {
	const settings = getSettings();
	if (state.paused) return;
	const text = ocrLineText(rawText);
	if (text === null) return;
	logDebug({ type: 'line', text, received: rawText });
	if (ocr.line !== null) ocr.earlierLines = [...ocr.earlierLines, ocr.line].slice(-Math.max(1, settings.ocrEarlierLines));
	ocr.line = { text, shown };
	if (!matchesWebsocketLines(settings)) return;
	ocr.awaitingLine = true;
	// While the game is paused, its window doesn't change: the text stays, and the window is read again for the line
	// (in the OCR overlay; the Floating Window's reading waits for the line as usual).
	if (gamepad.pausing && settings.ocrMode) {
		void readOcrNow();
		return;
	}
	clearOcrText();
	nativeCall('ocr', { action: 'cue' }).catch(() => {});
}

function ocrLineAt(x, y) {
	if (!getSettings().ocrMode || ocr.covered || $('#ocr-layer').hidden) return null;
	return document.elementFromPoint(x, y)?.closest('#ocr-text .ocr-line') ?? null;
}

function scanOcr(x, y, mods, lineElement, delay = getSettings().scanDelay) {
	const settings = getSettings();
	ocr.hoveredAt = Date.now();
	clearTimeout(scan.timer);
	const input = matchScanInput(settings.scanModifier, settings.scanInputs, mods);
	if (ocr.stale || ocr.deferred) {
		// Only a hover that would have looked something up (with the keys held then).
		ocr.skipped = ocr.deferred || input === null ? null : { x, y, at: Date.now() };
		return;
	}
	if (input === null) return;
	const vertical = lineElement.style.writingMode === 'vertical-rl';
	const scanAtPoint = () => void scanSource(getTextSourceFromPoint(x, y), vertical, input);
	if (input.passive) {
		scan.timer = setTimeout(scanAtPoint, delay);
	} else {
		scanAtPoint();
	}
}

/**
 * Once the text shown is current again (a reading was drawn, or it was read unchanged), looks up the word under the
 * pointer if a hover there was skipped meanwhile (see ocr.skipped) and the pointer hasn't moved since: lookups only
 * start when the pointer moves, so a pointer resting on the text would otherwise get no popup. The scan input must
 * have matched then and still match with the keys held now, and the scan delay counts from the hover.
 */
function scanSkippedOcr() {
	const skipped = ocr.skipped;
	if (!skipped || ocr.stale || ocr.deferred) return;
	ocr.skipped = null;
	const { x, y, at } = skipped;
	if (lastPointer?.x !== x || lastPointer?.y !== y || gamepad.focus || popupManager.hitTest(x, y)) return;
	if (!box.hidden && rectContains(box.getBoundingClientRect(), x, y)) return;
	const line = ocrLineAt(x, y);
	if (!line) return;
	logEvent('hover looked up once the text was current', { waited: Date.now() - at });
	scanOcr(x, y, lastPointer.mods, line, Math.max(0, getSettings().scanDelay - (Date.now() - at)));
}

// Game controllers (Gamepads.swift). The host sends the held controls by GameController's names ("Button A",
// "Direction Pad Left", "Left Thumbstick Up"). The controller scan key's buttons give the text controller focus: the
// D-pad (or a stick) then moves through the text box or the OCR overlay's text until they're pressed again. It moves by
// character (a cursor whose word is looked up once it rests) or by word, as Scan resolution says; either way, the
// popup opens once it rests for gamepadPopupDelay. Popup shortcuts can have buttons too. While the text has controller
// focus, or a popup with such shortcuts is open, the host holds the controllers, so the game doesn't get their presses.

const gamepad = {
	held: [],
	// The buttons held together since none were, which count as a combination once they're all let go.
	combo: [],
	focus: false,
	// By word: the word the controller is on (a TextSource), and the start of the word before each move forward, for
	// moving back.
	word: null,
	history: [],
	// By character: the character the cursor is on ({node, offset}, and its index for when the text is redrawn).
	cursor: null,
	lookupTimer: null,
	// The direction held, which repeats after a moment.
	direction: null,
	repeatTimer: null,
	// A move is being looked up; one more pressed meanwhile waits for it.
	moving: false,
	queued: null,
	// Whether the host was asked to hold the controllers.
	holding: null,
	// Whether the host was asked to pause the game, and its answer (updateGamePause).
	pausing: false,
	pauseCall: null,
	// Counts focusPaused's calls: one whose reading comes after another started does nothing.
	pausedFocus: 0,
	// Counts the times the controller got or lost focus: a move still looking up from before doesn't go on.
	focusChanges: 0,
	// The OCR overlay when the text got controller focus: switching drops it.
	ocrMode: null,
};

/** The direction of a control that moves through the text (the D-pad's, or a stick's: a Joy-Con on its own has only
 * one), or null. */
const moveDirection = (name) => /^(?:Direction Pad|Left Thumbstick|Right Thumbstick) (Up|Down|Left|Right)$/.exec(name)?.[1] ?? null;

const isDirectionControl = (name) => moveDirection(name) !== null;

const sameButtons = (a, b) => a.length === b.length && a.every((name) => b.includes(name));

const movesByCharacter = () => getSettings().scanResolution !== 'word';

function controllerHotkeys() {
	return popupHotkeys().filter(({ buttons }) => Array.isArray(buttons) && buttons.length > 0);
}

/** The popup shortcuts that are on, with an action MacPopup supports (see popupHotkeyActions). */
function popupHotkeys() {
	return (getSettings().hotkeys ?? []).filter(({ enabled, action }) => enabled && popupHotkeyActions.has(action));
}

// Settings → Scanning → Pause and scan shortcut: the game is paused until it's pressed again (togglePausedScan).
const pausedScan = { on: false };

/**
 * Settings → Scanning → Pause the game: the game is frozen while a popup is open, while the controller has focus, or
 * after the pause and scan shortcut. Returns once it is.
 */
function updateGamePause() {
	const paused = !!getSettings().gamePause && (gamepad.focus || pausedScan.on || popupManager.visiblePopups().length > 0);
	if (paused !== gamepad.pausing) {
		gamepad.pausing = paused;
		gamepad.pauseCall = nativeCall('gamePause', { pause: paused }).catch(() => {});
	}
	return gamepad.pauseCall;
}

function updateGamepadHold() {
	updateGamePause();
	const hold = gamepad.focus || (popupManager.visiblePopups().length > 0 && controllerHotkeys().length > 0);
	if (hold === gamepad.holding) return;
	gamepad.holding = hold;
	nativeCall('gamepadHold', { hold }).catch(() => {});
}

window.__macpopupGamepad = (held) => {
	const before = gamepad.held;
	gamepad.held = held;
	// A combination counts once all its buttons are let go, as Settings records it: it's every button held together
	// meanwhile, so a shortcut's buttons pressed along with another one make a different combination.
	const buttons = held.filter((name) => !isDirectionControl(name));
	if (buttons.length > 0) {
		gamepad.combo = [...new Set([...gamepad.combo, ...buttons])];
	} else if (gamepad.combo.length > 0) {
		const combo = gamepad.combo;
		gamepad.combo = [];
		const settings = getSettings();
		const scanButtons = settings.gamepadScanButtons ?? [];
		// Only while Anki Audio is on (which needs Anki integration), since otherwise a popup shortcut may use these
		// buttons (see buttonsNote in SettingsView.swift).
		const sentenceAudioOn = settings.sentenceAudioEnabled && settings.ankiEnabled;
		const sentenceAudioButtons = sentenceAudioOn ? (settings.sentenceAudioButtons ?? []) : [];
		const overlayHideButtons = settings.overlayHideButtons ?? [];
		const overlaySwitchButtons = settings.overlaySwitchButtons ?? [];
		if (scanButtons.length > 0 && sameButtons(combo, scanButtons)) {
			setControllerFocus(!gamepad.focus);
		} else if (sentenceAudioButtons.length > 0 && sameButtons(combo, sentenceAudioButtons)) {
			logEvent('controller: the Anki Audio buttons', { buttons: combo });
			nativeCall('pressSentenceAudio').catch(() => {});
		} else if (overlayHideButtons.length > 0 && sameButtons(combo, overlayHideButtons)) {
			nativeCall('toggleOverlayVisible', { from: 'controller' }).catch(() => {});
		} else if (overlaySwitchButtons.length > 0 && sameButtons(combo, overlaySwitchButtons)) {
			nativeCall('switchOverlay', { from: 'controller' }).catch(() => {});
		} else if (popupManager.visiblePopups().length > 0) {
			const hotkey = controllerHotkeys().find((hotkey) => sameButtons(combo, hotkey.buttons));
			if (hotkey) {
				runHotkey(hotkey, 'controller');
			} else {
				// (Without a popup, the buttons are the game's.)
				logEvent('controller: no popup shortcut for these buttons', { buttons: combo });
			}
		}
	}
	const directions = held.map(moveDirection).filter(Boolean);
	const pressed = directions.find((direction) => !before.map(moveDirection).includes(direction));
	if (!gamepad.focus) return;
	if (pressed) holdDirection(pressed);
	else if (!directions.includes(gamepad.direction)) holdDirection(null);
};

/**
 * Before Anki Audio’s backlog capture (see SentenceAudio.swift), when the overlays are hidden (see AppDelegate.swift), and
 * when you switch to another app while the controller is held (see Gamepads.swift): closes the popups and gives the
 * controller back.
 */
window.__macpopupReleaseForGame = () => {
	logEvent('popups closed and the controller let go, for the game (another app, or Anki Audio)');
	if (gamepad.focus) {
		setControllerFocus(false);
	} else {
		popupManager.closeAll();
		clearMainScan();
	}
	updateGamepadHold();
};

function setControllerFocus(focus) {
	if (focus === gamepad.focus) return;
	logEvent(focus ? 'controller focus' : 'controller focus ended');
	// A move still under way is left to finish on its own (see moveWord).
	gamepad.focusChanges++;
	gamepad.moving = false;
	gamepad.queued = null;
	holdDirection(null);
	clearTimeout(gamepad.lookupTimer);
	gamepad.word = null;
	gamepad.history = [];
	setTextCursor(null);
	if (focus && getSettings().gamePause && getSettings().ocrMode) {
		void focusPaused();
		return;
	}
	if (focus) {
		if (!hasControllerText()) return;
		gamepad.focus = true;
		gamepad.ocrMode = !!getSettings().ocrMode;
		void moveController(null);
	} else {
		gamepad.focus = false;
		popupManager.closeAll();
		clearMainScan();
	}
	updateGamepadHold();
}

/** Whether there's text for the controller to move in, telling the user when there isn't. */
function hasControllerText() {
	if (controllerChars().length > 0) return true;
	logEvent('no text to look up', ocrTextState());
	showToast('No text to look up');
	return false;
}

/**
 * Controller focus in the OCR overlay with Pause the game: the game is paused at once, and its window read as it is then,
 * even if the text was still changing (e.g. drawn a character at a time), so the controller starts on what's on screen.
 * Moves meanwhile wait for the reading.
 */
async function focusPaused() {
	const round = ++gamepad.pausedFocus;
	gamepad.focus = true;
	gamepad.ocrMode = true;
	gamepad.moving = true;
	updateGamepadHold();
	await updateGamePause();
	await readOcrNow();
	if (round !== gamepad.pausedFocus) return;
	gamepad.moving = false;
	// A move meanwhile (see holdDirection) is made once the controller starts.
	const queued = gamepad.queued;
	gamepad.queued = null;
	if (!gamepad.focus) return;
	if (!hasControllerText()) {
		setControllerFocus(false);
		return;
	}
	const focus = gamepad.focusChanges;
	await moveController(null);
	if (queued && gamepad.focus && focus === gamepad.focusChanges && !gamepad.moving) void moveController(queued);
}

/**
 * The pause and scan shortcut: pauses the game and, in the OCR overlay, has its window read as it is (as focusPaused does),
 * so that whatever's on screen can be hovered over; pressed again (or once you switch to another app, see
 * GamePause.onSwitchAway), closes the popups and lets the game go on.
 */
async function togglePausedScan() {
	if (pausedScan.on) {
		logEvent('pause and scan off');
		pausedScan.on = false;
		popupManager.closeAll();
		clearMainScan();
		updateGamepadHold();
		return;
	}
	if (!getSettings().gamePause) return;
	logEvent('pause and scan on');
	pausedScan.on = true;
	updateGamepadHold();
	await updateGamePause();
	if (pausedScan.on && getSettings().ocrMode) await readOcrNow();
}

window.__macpopupPauseShortcut = () => void togglePausedScan();
window.__macpopupEndPausedScan = () => {
	if (!pausedScan.on) return;
	logEvent('pause and scan ending: switched to another app');
	void togglePausedScan();
};

/** Moves in `direction` now, and again every 150 ms after it's held for 400 ms; null stops. */
function holdDirection(direction) {
	clearTimeout(gamepad.repeatTimer);
	gamepad.direction = direction;
	if (!direction) return;
	const step = () => {
		if (gamepad.moving) {
			gamepad.queued = direction;
			return;
		}
		void moveController(direction);
	};
	step();
	const repeat = () => {
		if (gamepad.direction !== direction) return;
		step();
		gamepad.repeatTimer = setTimeout(repeat, 150);
	};
	gamepad.repeatTimer = setTimeout(repeat, 400);
}

// The text

/** The lines the controller moves through: the OCR overlay's text, or the text box's. */
function controllerLines() {
	if (getSettings().ocrMode) {
		// Not ocr.covered: that's about where the pointer is, which the controller doesn't use.
		if (ocr.stale || $('#ocr-layer').hidden) return [];
		return [...$('#ocr-text').querySelectorAll('.ocr-line')];
	}
	return box.hidden ? [] : [...linesElement.querySelectorAll('p[data-line-id]')];
}

/** The characters of those lines in order, each {node, offset, line}: not spaces or furigana. */
function controllerChars() {
	const chars = [];
	for (const line of controllerLines()) {
		const walker = document.createTreeWalker(line, NodeFilter.SHOW_TEXT, {
			acceptNode: (node) => (node.parentElement?.closest('rt, rp') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT),
		});
		for (let node = walker.nextNode(); node; node = walker.nextNode()) {
			for (let offset = 0; offset < node.data.length; offset += node.data.codePointAt(offset) > 0xffff ? 2 : 1) {
				if (node.data[offset].trim()) chars.push({ node, offset, line });
			}
		}
	}
	return chars;
}

function charRange({ node, offset }) {
	const range = document.createRange();
	range.setStart(node, offset);
	range.setEnd(node, offset + (node.data.codePointAt(offset) > 0xffff ? 2 : 1));
	return range;
}

const charRect = (char) => charRange(char).getBoundingClientRect();

const isVerticalLine = (line) => (line.classList.contains('ocr-line') ? line.style.writingMode === 'vertical-rl' : !!getSettings().displayVertical);

/** Where the controller starts: the first character of the text box's newest line, or firstOcrIndex in the OCR overlay. */
function firstIndex(chars) {
	if (getSettings().ocrMode) return firstOcrIndex(chars);
	const newest = chars[getSettings().reverseLineOrder ? 0 : chars.length - 1];
	return chars.findIndex((char) => char.line === newest.line);
}

/**
 * Where the controller starts in the OCR overlay, in the dialogue area if it has text: where the newest line on screen
 * starts, which can be within a row (the host's ids only grow; see setLines), preferring lines received over WebSocket,
 * since a reading's other rows are mostly a name or the game's buttons. Text that has no line yet (e.g. it's still
 * being drawn) starts on the bottom or top paragraph (gamepadOcrStart; in vertical text, the leftmost or rightmost).
 */
function firstOcrIndex(chars) {
	const lines = [...new Set(chars.map((char) => char.line))];
	const dialogue = lines.filter((line) => line.dataset.area === '0');
	const candidates = dialogue.length > 0 ? dialogue : lines;
	const isCandidate = new Set(candidates);
	let start = -1;
	let newest = null;
	chars.forEach((char, index) => {
		const id = ocrCharOf(char.node.parentElement)?.line?.id;
		if (!isCandidate.has(char.line) || typeof id !== 'number') return;
		const rank = [char.line.classList.contains('ocr-matched') ? 1 : 0, id];
		if (newest === null || rank[0] > newest[0] || (rank[0] === newest[0] && rank[1] > newest[1])) {
			newest = rank;
			start = index;
		}
	});
	if (start >= 0) return start;
	// Paragraphs are separated by "\n" text nodes (see renderLines).
	const paragraphs = [];
	let paragraph = [];
	for (const node of $('#ocr-text').childNodes) {
		if (node.nodeType === Node.TEXT_NODE) {
			if (paragraph.length > 0) paragraphs.push(paragraph);
			paragraph = [];
		} else if (isCandidate.has(node)) {
			paragraph.push(node);
		}
	}
	if (paragraph.length > 0) paragraphs.push(paragraph);
	const firstOf = (line) => Math.max(0, chars.findIndex((char) => char.line === line));
	if (paragraphs.length === 0) return firstOf(candidates[0]);
	const vertical = isVerticalLine(paragraphs[0][0]);
	const top = getSettings().gamepadOcrStart === 'top';
	// How far toward the start position a paragraph reaches: down (or left in vertical text) for Bottom.
	const reach = (paragraph) => {
		const rects = paragraph.map((line) => line.getBoundingClientRect());
		if (vertical) return top ? Math.max(...rects.map((rect) => rect.right)) : -Math.min(...rects.map((rect) => rect.left));
		return top ? -Math.min(...rects.map((rect) => rect.top)) : Math.max(...rects.map((rect) => rect.bottom));
	};
	return firstOf(paragraphs.reduce((best, paragraph) => (reach(paragraph) > reach(best) ? paragraph : best))[0]);
}

/**
 * Where the controller's word (or else the word shown) is in `chars`: its first character's index, and the index after
 * it (-1 past the end).
 */
function controllerWord(chars) {
	const range = gamepad.word?.range ?? (popupManager.visiblePopups().length > 0 ? scan.source?.range : null);
	if (!range) return null;
	// Before the word, in it, or from its end on.
	const place = ({ node, offset }) => {
		const compared = range.comparePoint(node, offset);
		return compared === 0 && node === range.endContainer && offset === range.endOffset ? 1 : compared;
	};
	const start = chars.findIndex((char) => place(char) >= 0);
	if (start < 0 || place(chars[start]) !== 0) return null;
	return { start, next: chars.findIndex((char) => place(char) > 0) };
}

/**
 * The character `direction` goes to from `chars[index]`, or -1. Along the line (right in horizontal text, down in
 * vertical) is the next character, and back the one before; across lines, on the nearest line that way, the one
 * nearest along it.
 */
function charIndexToward(chars, index, direction) {
	const vertical = isVerticalLine(chars[index].line);
	if (direction === (vertical ? 'Down' : 'Right')) return index + 1 < chars.length ? index + 1 : -1;
	if (direction === (vertical ? 'Up' : 'Left')) return index - 1;
	const upDown = direction === 'Up' || direction === 'Down';
	const sign = direction === 'Down' || direction === 'Right' ? 1 : -1;
	const along = (rect) => (upDown ? rect.top + rect.height / 2 : rect.left + rect.width / 2);
	const across = (rect) => (upDown ? rect.left + rect.width / 2 : rect.top + rect.height / 2);
	const from = charRect(chars[index]);
	const size = upDown ? from.height : from.width;
	const ahead = chars
		.map((char, i) => ({ i, rect: charRect(char) }))
		.map((char) => ({ ...char, distance: sign * (along(char.rect) - along(from)) }))
		.filter(({ distance }) => distance > size / 2);
	if (ahead.length === 0) return -1;
	const nearest = Math.min(...ahead.map(({ distance }) => distance));
	const line = ahead.filter(({ distance }) => distance <= nearest + size / 2);
	return line.reduce((best, char) => (Math.abs(across(char.rect) - across(from)) < Math.abs(across(best.rect) - across(from)) ? char : best)).i;
}

/** Scrolls the text box so a character in it shows. */
function scrollToChar(char) {
	if (!linesElement.contains(char.node)) return;
	const rect = charRect(char);
	const view = linesElement.getBoundingClientRect();
	if (rect.top < view.top) linesElement.scrollTop -= view.top - rect.top;
	else if (rect.bottom > view.bottom) linesElement.scrollTop += rect.bottom - view.bottom;
	if (rect.left < view.left) linesElement.scrollLeft -= view.left - rect.left;
	else if (rect.right > view.right) linesElement.scrollLeft += rect.right - view.right;
}

/**
 * Looks up the word starting at a character, showing its popup after `delay`. Returns whether there's one.
 * @param {() => void} [onFound] Called as soon as the word is found and highlighted (before its popup shows).
 */
async function lookUpAt(char, delay = 0, onFound = undefined) {
	scrollToChar(char);
	const source = textSourceAt(char.node, char.offset);
	const found = await scanSource(source, isVerticalLine(char.line), undefined, { quiet: true, delay, onFound });
	if (found && !movesByCharacter()) holdShownWord();
	return found;
}

/** Makes the word shown the controller's. Without "Select matched text", the cursor's highlight shows which it is. */
function holdShownWord() {
	gamepad.word = scan.source;
	highlightCursor(getSettings().selectMatchedText ? null : scan.source.range.cloneRange());
}

const popupDelay = () => Math.max(0, Number(getSettings().gamepadPopupDelay) || 0);

function moveController(direction) {
	return movesByCharacter() ? moveCursor(direction) : moveWord(direction);
}

// Moving by word

/**
 * Looks up the word at `chars[index]`, or else at the next character in `step` (1 or -1) where there's one, within 20
 * characters (e.g. past punctuation). Returns whether it found one.
 */
async function lookUpFrom(chars, index, step) {
	const focus = gamepad.focusChanges;
	for (let i = index, tries = 0; i >= 0 && i < chars.length && tries < 20; i += step, tries++) {
		const found = await lookUpAt(chars[i], popupDelay());
		if (!gamepad.focus || focus !== gamepad.focusChanges) return false;
		if (found) return true;
	}
	return false;
}

/**
 * Moves to the word in `direction`: along the line to the next word (from where the controller's word ends) or back to
 * the one before (the word it moved on from, or else the nearest character before it with one), across lines to the
 * nearest character's. Null starts on the word shown, or else looks up the first one. The word is highlighted at once,
 * and its popup opens once the controller rests for gamepadPopupDelay (the popup shown closes at the move).
 */
async function moveWord(direction) {
	const focus = gamepad.focusChanges;
	gamepad.moving = true;
	try {
		// A reading that waited for the popups to close (see ocr.deferred) is the text to move through.
		applyDeferredOcr();
		const chars = controllerChars();
		if (chars.length === 0) return;
		const word = controllerWord(chars);
		// The popup shown closes as the controller moves on (unless the next one opens at once), and stays at an end.
		const moveTo = (index, step) => {
			if (popupDelay() > 0) popupManager.closeAll();
			return lookUpFrom(chars, index, step);
		};
		if (!word) {
			gamepad.word = null;
			gamepad.history = [];
			await lookUpFrom(chars, firstIndex(chars), 1);
			return;
		}
		if (!direction) {
			// Starting on the popup shown: its word is the controller's from now on.
			if (!gamepad.word) holdShownWord();
			return;
		}
		const start = chars[word.start];
		const vertical = isVerticalLine(start.line);
		if (direction === (vertical ? 'Down' : 'Right')) {
			if (word.next < 0) return;
			gamepad.history.push({ node: start.node, offset: start.offset });
			await moveTo(word.next, 1);
		} else if (direction === (vertical ? 'Up' : 'Left')) {
			const previous = gamepad.history.pop();
			const index = previous ? chars.findIndex((char) => char.node === previous.node && char.offset === previous.offset) : -1;
			if (index >= 0) {
				await moveTo(index, 1);
			} else {
				gamepad.history = [];
				if (word.start > 0) await moveTo(word.start - 1, -1);
			}
		} else {
			const index = charIndexToward(chars, word.start, direction);
			if (index < 0) return;
			gamepad.history = [];
			await moveTo(index, 1);
		}
	} finally {
		// Unless focus was lost meanwhile (see setControllerFocus): the moves from now on aren't this one's. (Not a
		// return, which would drop an error thrown above.)
		if (focus === gamepad.focusChanges) {
			gamepad.moving = false;
			const queued = gamepad.queued;
			gamepad.queued = null;
			if (queued && gamepad.focus) void moveController(queued);
		}
	}
}

// Moving by character

/** Shows the controller's place in the text (a range, or null for none) with the "gamepad" highlight boxes. */
function highlightCursor(range) {
	showHighlight(highlightBoxes, 'gamepad', range ? [range] : []);
}

/** Puts the cursor on a character of `chars` (null removes it). */
function setTextCursor(char, index = -1) {
	gamepad.cursor = char && { node: char.node, offset: char.offset, index };
	highlightCursor(char && charRange(char));
}

/** The cursor's index in `chars`: where its character is, else (the text was redrawn) the same index. */
function cursorIndex(chars) {
	const { node, offset, index } = gamepad.cursor;
	const found = chars.findIndex((char) => char.node === node && char.offset === offset);
	return found >= 0 ? found : Math.min(Math.max(index, 0), chars.length - 1);
}

/**
 * Moves the cursor a character in `direction` (see charIndexToward), closing the popups, and looks up the word starting
 * there once it rests for gamepadPopupDelay. At an end of the text it stays, and so does the popup. Null starts it: at
 * the start of the word shown (e.g. after switching from moving by word), or else at the first character.
 */
function moveCursor(direction) {
	// A reading that waited for the popups to close (see ocr.deferred) is the text to move through, so the cursor
	// keeps its index in it.
	applyDeferredOcr();
	const chars = controllerChars();
	if (chars.length === 0) return;
	let index;
	if (gamepad.cursor) {
		index = cursorIndex(chars);
		if (direction) index = charIndexToward(chars, index, direction);
		if (index < 0) return;
	} else {
		index = controllerWord(chars)?.start ?? firstIndex(chars);
	}
	clearTimeout(gamepad.lookupTimer);
	if (popupManager.visiblePopups().length > 0 || scan.pending) {
		// A popup for where the cursor was doesn't open after it moved on.
		popupManager.closeAll();
		clearMainScan();
	}
	setTextCursor(chars[index], index);
	scrollToChar(chars[index]);
	gamepad.lookupTimer = setTimeout(() => void lookUpCursor(), popupDelay());
}

async function lookUpCursor() {
	if (!gamepad.focus || !gamepad.cursor) return;
	const chars = controllerChars();
	if (chars.length === 0) return;
	const index = cursorIndex(chars);
	setTextCursor(chars[index], index);
	// The matched word's highlight shows where the cursor is, from when it's found.
	await lookUpAt(chars[index], 0, () => {
		if (gamepad.cursor?.index === index && getSettings().selectMatchedText) highlightCursor(null);
	});
}

// Settings

/** The Fonts panel's effects (settings.boxFontEffects), over the theme's. */
function applyFontEffects(effects) {
	linesElement.style.color = effects.color ?? '';
	$('#box-background').style.backgroundColor = effects.backgroundColor ?? '';
	const { shadow } = effects;
	linesElement.style.textShadow = shadow ? `${shadow.x}px ${shadow.y}px ${shadow.blur}px ${shadow.color}` : '';
	// The underline on each line (app.css) and the strikethrough on all of them, as each has its own style and color.
	// (WebKit's text-decoration shorthand takes only the line.)
	const decorate = (prefix, line, style, color) => {
		linesElement.style.setProperty(`${prefix}line`, style ? line : 'none');
		linesElement.style.setProperty(`${prefix}style`, style === 'double' ? 'double' : 'solid');
		linesElement.style.setProperty(`${prefix}color`, color ?? 'currentcolor');
	};
	decorate('--underline-', 'underline', effects.underline, effects.underlineColor);
	decorate('text-decoration-', 'line-through', effects.strikethrough, effects.strikethroughColor);
}

function applySettings(settings) {
	document.documentElement.dataset.theme = settings.theme;
	// For the fonts' glyph shapes, e.g. Chinese or Japanese forms of the same character.
	const lang = settings.language === 'xxx' ? '' : settings.language;
	document.documentElement.lang = lang;
	$('#ocr-text').lang = lang;
	const shown = box.hidden && !settings.ocrMode;
	// Before the font, writing direction or line order change the scroll position.
	const atEnd = isScrolledToEnd();
	box.hidden = !!settings.ocrMode;
	showOcrBoxes();
	if (!settings.ocrMode) setOcrWindow({ visible: false });
	box.style.setProperty('--box-opacity', `${settings.boxOpacity}`);
	linesElement.style.fontSize = `${settings.fontSize}px`;
	linesElement.style.fontFamily = settings.boxFontFamily ? JSON.stringify(settings.boxFontFamily) : '';
	applyFontEffects(settings.boxFontEffects ?? {});
	linesElement.style.writingMode = settings.displayVertical ? 'vertical-rl' : 'horizontal-tb';
	$('#user-css').textContent = settings.customCSS;
	$('#popup-outer-custom-css').textContent = settings.customPopupOuterCss;
	applyBoxRect(settings.boxRect ?? defaultBoxRect());

	const renderKey = JSON.stringify([
		settings.showFurigana,
		settings.furiganaReadingMode,
		settings.termSpacing,
		settings.linePadding,
		settings.preserveWhitespace,
		settings.showLinePoints,
		settings.reverseLineOrder,
		settings.displayVertical,
	]);
	if (renderKey !== state.renderKey) {
		state.renderKey = renderKey;
		rerenderLines();
	}
	// It doesn't scroll while it's hidden by the OCR overlay, which keeps adding lines.
	if (atEnd || shown) scrollToEnd();
	syncSockets();
	updateOcrWebsocket();
	renderClipboardButton();
	renderOcrButton();
	renderAudioButton();
	popupManager.applySettings();
	reportHitRects();
	// Without the scan key's buttons, or in the other mode, the text no longer has controller focus.
	if (gamepad.focus && ((settings.gamepadScanButtons ?? []).length === 0 || !!settings.ocrMode !== gamepad.ocrMode)) setControllerFocus(false);
	if (pausedScan.on && !settings.gamePause) {
		logEvent('pause and scan off: Pause the game was turned off');
		pausedScan.on = false;
		updateGamepadHold();
	}
	updateHotkeys();
}

function renderClipboardButton() {
	const button = $('#clipboard-button');
	const enabled = !!getSettings().clipboardMonitor;
	button.innerHTML = icon(enabled ? mdiClipboardTextOutline : mdiClipboardOffOutline);
	button.title = 'Clipboard';
	button.classList.toggle('text-green-700', enabled);
}

function renderOcrButton() {
	const button = $('#ocr-button');
	const enabled = !!getSettings().floatingWindowOCR;
	button.innerHTML = icon(mdiTextRecognition);
	button.title = 'OCR';
	button.classList.toggle('text-green-700', enabled);
}

function renderAudioButton() {
	const button = $('#audio-button');
	const enabled = !!getSettings().floatingWindowAudio;
	const loading = enabled && state.audioLoading;
	const unavailable = enabled && !loading && state.audioUnavailable;
	// On, but nothing is listened to while IINA's video is transcribed from its file.
	const iina = enabled && state.iinaTranscribing;
	button.innerHTML = icon(mdiAccountVoice);
	button.title = iina ? 'Audio (IINA transcription running)' : loading ? 'Audio (loading…)' : unavailable ? 'Audio (not loaded)' : 'Audio';
	button.classList.toggle('text-green-700', enabled && !loading && !unavailable && !iina);
	button.classList.toggle('text-warning', loading && !iina);
	button.classList.toggle('text-red-500', unavailable || iina);
}

// From the host (AudioTranscriber.swift): whether a speech recognition model is loading.
window.__macpopupAudioLoading = (loading) => {
	state.audioLoading = loading;
	renderAudioButton();
};

// From the host: whether an IINA video is transcribed from its file (VideoTranscriber.swift), so nothing is listened to.
window.__macpopupIinaTranscribing = (running) => {
	state.iinaTranscribing = running;
	renderAudioButton();
};

// From the host: whether the model chosen couldn't be loaded.
window.__macpopupAudioUnavailable = (unavailable) => {
	state.audioUnavailable = unavailable;
	renderAudioButton();
};

function renderPauseButton() {
	const button = $('#pause-button');
	button.innerHTML = icon(state.paused ? mdiPlay : mdiPause);
	button.title = state.paused ? 'Resume' : 'Pause';
	button.classList.toggle('text-warning', state.paused);
}

async function main() {
	const [settings, saved] = await Promise.all([loadSettings(), nativeCall('lines').catch(() => [])]);
	onSettingsChanged(applySettings);
	watchYomitanProfile(() => {
		popupManager.applySettings();
		$('#popup-outer-custom-css').textContent = getSettings().customPopupOuterCss;
	});
	void refreshYomitanProfile();
	// Right-button scan inputs shouldn't open the context menu or select the word.
	preventRightClickSelection(document, getSettings);

	$('#clear-button').innerHTML = icon(mdiDeleteSweep);
	$('#settings-button').innerHTML = icon(mdiCog);
	$('#hide-button').innerHTML = icon(mdiEyeOff);
	renderPauseButton();
	$('#pause-button').addEventListener('click', () => {
		state.paused = !state.paused;
		renderPauseButton();
		updateOcrWebsocket();
	});
	$('#clipboard-button').addEventListener('click', () => void saveSettings({ clipboardMonitor: !getSettings().clipboardMonitor }));
	$('#ocr-button').addEventListener('click', () => void saveSettings({ floatingWindowOCR: !getSettings().floatingWindowOCR }));
	$('#audio-button').addEventListener('click', () => void saveSettings({ floatingWindowAudio: !getSettings().floatingWindowAudio }));
	$('#clear-button').addEventListener('click', clearLines);
	$('#settings-button').addEventListener('click', () => nativeCall('openSettings'));
	$('#hide-button').addEventListener('click', () => nativeCall('setOverlayVisible', { visible: false }));
	setUpDrag($('#drag-handle'), (rect, dx, dy) => ({ ...rect, x: rect.x + dx, y: rect.y + dy }));
	setUpDrag($('#resize-handle'), (rect, dx, dy) => ({ ...rect, width: rect.width + dx, height: rect.height + dy }));
	linesElement.addEventListener('pointerdown', () => popupManager.closeAll());
	// Scrolling by hand moves the looked-up word; scrolling to show new lines keeps the popup open.
	linesElement.addEventListener('wheel', () => popupManager.closeAll(), { passive: true });
	window.addEventListener('resize', () => applyBoxRect(getSettings().boxRect ?? defaultBoxRect()));
	// Buttons coming and going (settings, WebSocket connections) change the box's narrowest (a drag applies it itself).
	new ResizeObserver(() => {
		if (!box.classList.contains('dragging')) applyBoxRect(getSettings().boxRect ?? defaultBoxRect());
	}).observe(boxButtons);

	// The box, the OCR overlay's boxes, toasts, tooltips and highlights coming and going (popups tell it themselves, see
	// PopupManager.show and hide).
	const drawn = new MutationObserver(() => void updateDrawing());
	for (const element of [box, $('#ocr-layer'), $('#ocr-toast'), tooltip.node]) {
		drawn.observe(element, { attributes: true, attributeFilter: ['hidden', 'class'] });
	}
	for (const { layer } of highlightBoxes) drawn.observe(layer, { childList: true });

	applySettings(settings);
	void updateDrawing();
	prependLines(saved ?? []);
	// Also when there are none: the host may still have the lines from before a reload.
	sendLines();
	nativeCall('ocr', { action: 'ready' }).catch(() => {});
}

main().catch((e) => log('Overlay failed to start', e));
