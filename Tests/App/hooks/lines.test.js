// Text hooks (TextHooks.swift, window.__macpopupHooks in overlay.js), with fake-hooks.swift as the hooks package's
// helper: MacPopup starts it as Select Hook… does, gets its state (the programs, then the hooked game and its
// threads, the remembered one selected), sends it commands, and the page shows the game's lines from its WebSocket
// (with its icon beside the others) until the helper is stopped. Disconnected by hand in the Floating Window, it's
// connected again in the OCR overlay with Match and fix OCR on (which hides the icons).
// settings: {"ocrWindow": {"ownerName": "No Such App", "title": "Game"}}
// setup: zsh "$REPO/Tests/App/hooks/make-package.sh"
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// mock: MOCK_RUN_FILES=1
// timeout: 60

test('overlay', async () => {
	const icon = () => document.querySelector('#socket-icons [title="Text hooks"]');
	let status = await native('debugHooks', { action: 'start' });
	equal([status.running, status.problem], [true, null], 'the helper starts (running, problem)');
	status = await until('the helper\'s state', async () => {
		const now = await native('debugHooks');
		return now.setup === 'connected' && now;
	});
	equal(status.programs, ['Game.exe', 'notepad.exe'], 'the programs in Windows');
	await until('the hooks\' WebSocket connected', () => icon()?.classList.contains('text-green-700'));
	expect(true, 'the hooks\' WebSocket is connected, with its icon');

	await native('debugHooks', { action: 'send', command: { cmd: 'hook', pid: 7240 } });
	await lineWith('「テストの台詞です。」');
	expect(true, 'the hooked game\'s line is in the text box');
	status = await native('debugHooks');
	equal(status.game, 'connected', 'the game is hooked');
	equal(status.threads.map((thread) => thread.order), [-1, 0], 'its threads, the remembered one selected');

	await native('debugHooks', { action: 'send', command: { cmd: 'select', threads: status.threads.map((thread) => thread.key) } });
	await lineWith('メニューを開いた。');
	expect(true, 'a line of the thread selected next is in the text box');
	const commands = logLines(await runFile('hooks-commands.jsonl')).map((line) => JSON.parse(line).cmd);
	equal(commands, ['hook', 'select'], 'the commands the helper got');

	icon().click();
	await until('the hooks\' WebSocket disconnected', () => icon()?.classList.contains('text-red-500'));
	await wait(1500);
	expect(icon().classList.contains('text-red-500'), 'disconnected by hand, it stays disconnected');
	await native('setSettings', { json: JSON.stringify({ ...JSON.parse(await native('getSettings')), ocrMode: true, ocrUseWebsocket: true }) });
	await until('the hooks\' WebSocket connected again', () => icon()?.classList.contains('text-green-700'));
	expect(true, 'in the OCR overlay with Match and fix OCR on, it\'s connected again');
	await native('setSettings', { json: JSON.stringify({ ...JSON.parse(await native('getSettings')), ocrMode: false }) });

	status = await native('debugHooks', { action: 'stop' });
	equal([status.running, status.game], [false, null], 'the helper is stopped (running, game)');
	await until('the hooks\' icon gone', () => !icon());
	expect(true, 'the hooks\' icon is gone with it');
});
