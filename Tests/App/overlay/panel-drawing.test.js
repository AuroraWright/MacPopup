// The overlay's panel is transparent while the page draws nothing (OverlayController.setDrawing): in OCR Mode over
// windows/slanted.swift with nothing pointed at, it goes transparent within 2 s; pointing at a character opens a popup
// only once the panel shows again (the host has applied it before the popup's frame is visible); closing it keeps the
// panel showing for a moment, then it's transparent again; a toast shows it; and a popup opens as soon as before
// (under 300 ms from pointing each time).
// mock: MOCK_RUN_FILES=1
// settings: {"ocrMode": true, "ocrEngine": "liveText", "ocrCloudEngine": "none", "ocrWindow": {"ownerName": "slanted", "title": "Slanted Test"}, "ocrRegions": [], "ocrUseWebsocket": false, "ocrMouseWatch": false, "ocrPollInterval": 100, "ocrShowBoxes": false, "screenshotHistory": 0, "scanDelay": 20, "scanModifier": "none", "autoHideResults": false, "hidePopupOnCursorExit": false, "ankiEnabled": false}
// beside: "$("$HARNESS/tools/build.sh" "$REPO/Tests/App/ocr-windows/windows/slanted.swift")" "Slanted Test"
// timeout: 90

test('overlay', async () => {
	await windowStep('shown ', 30000);
	const char = (t) => [...document.querySelectorAll('#ocr-text .ocr-char')].find((s) => s.textContent === t);
	await until('刃 and そ read', () => char('刃') && char('そ'), 30000);

	// The host's answers to setDrawing, in order.
	const applied = [];
	const handler = window.webkit.messageHandlers.native;
	const post = handler.postMessage.bind(handler);
	handler.postMessage = (message) => {
		const reply = post(message);
		if (message.cmd === 'setDrawing') void reply.then(() => applied.push(message.drawing), () => {});
		return reply;
	};
	const drawing = () => native('debugOverlayDrawing');
	await until('transparent with nothing drawn', async () => (await drawing()) === false, 3000);

	const popups = document.querySelector('#popups');
	const shown = () => new Promise((resolve) => {
		const observer = new MutationObserver(() => {
			if (!popupVisible()) return;
			observer.disconnect();
			resolve({ at: performance.now(), panel: applied.at(-1) });
		});
		observer.observe(popups, { subtree: true, childList: true, attributes: true, attributeFilter: ['style'] });
		setTimeout(() => { observer.disconnect(); resolve(null); }, 5000);
	});
	const times = [];
	for (const [i, t] of ['刃', 'そ', '刃'].entries()) {
		const seen = shown();
		const before = performance.now();
		const target = center(char(t).getBoundingClientRect());
		await native('debugMouse', { x: target.x, y: target.y });
		const popup = await seen;
		if (!expect(popup, `pointing at ${t} opened a popup`)) continue;
		times.push(Math.round(popup.at - before));
		equal(popup.panel, true, `the panel showed before the popup at ${t}`);
		equal(await drawing(), true, `the panel shows with the popup at ${t}`);

		await native('debugMouse', { x: 5, y: 5 });
		window.__macpopupOutsideClick?.();
		await until('popup closed', () => !popupVisible(), 5000);
		if (i === 0) {
			await wait(300);
			equal(await drawing(), true, 'the panel still shows just after the popup closed');
		}
		await until(`transparent again after ${t}'s popup`, async () => (await drawing()) === false, 3000);
	}
	log(`popup visible after ${times.join(' ')} ms`);
	expect(times.every((t) => t < 300), `each popup opened within 300 ms (${times.join(', ')})`);

	window.__macpopupToast('a toast');
	await until('a toast shows the panel', async () => (await drawing()) === true, 1000);
});
