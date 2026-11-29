// A captured window its app hides counts as closed (hider.swift; as Parallels hides its VM's window in Coherence
// mode), with fake-hooks.swift as the hooks package's helper: a game hooked while it's shown stays hooked while it's
// minimized (8 s), and is unhooked about 3 s after it's hidden; the setting is kept, and OCR finds the window closed.
// setup: zsh "$REPO/Tests/App/hooks/make-package.sh"
// settings: {"ocrWindow": {"ownerName": "hider", "title": "Hider window"}, "ocrRegions": [], "ocrMode": true, "ocrEngine": "liveText", "ocrCloudEngine": "none", "ocrShowBoxes": true, "gamePause": false, "ankiEnabled": false, "sentenceAudioEnabled": false}
// beside: "$("$HARNESS/tools/build.sh" "$REPO/Tests/App/hooks/hider.swift")"
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// mock: MOCK_RUN_FILES=1
// timeout: 90

test('overlay', async () => {
	const captured = async () => JSON.parse(await native('getSettings')).ocrWindow ?? null;
	await windowStep('start', 60000);
	await native('debugHooks', { action: 'start' });
	await until('the helper connected', async () => (await native('debugHooks')).setup === 'connected');
	await native('debugHooks', { action: 'send', command: { cmd: 'hook', pid: 7240 } });
	await until('the game hooked', async () => (await native('debugHooks')).game === 'connected');

	await windowStep('restored', 30000);
	equal((await native('debugHooks')).game, 'connected', 'still hooked after 8 s minimized');

	const hidden = await windowStep('hidden', 10000);
	await until('the game unhooked', async () => (await native('debugHooks')).game !== 'connected', 10000).catch(() => {});
	const after = Date.now() - hidden;
	equal((await native('debugHooks')).game === 'connected', false, 'unhooked once hidden');
	expect(after > 2500 && after < 8000, `about 3 s after (${after} ms)`);
	equal(await captured(), { ownerName: 'hider', title: 'Hider window' }, 'the captured window kept');
	const messages = (await debugRecords()).map((r) => r.message ?? '');
	expect(messages.includes('window closed or hidden'), 'OCR found the window closed');
	await native('debugHooks', { action: 'stop' });
});
