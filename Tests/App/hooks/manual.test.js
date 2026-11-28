// Text hooks' manual setup (Settings → Text Hooks → Open the Windows helper by hand, as without prlctl on Parallels
// Standard), with the real hooks package's helper (built by
// scripts/build-hooks.sh) and manual-driver.py as MacPopupHooks.exe in Windows: the helper waits for it, takes it only
// from a private network, says it's of an older build than the package, saves the Windows helper's zip (Save Windows
// Helper…) with the Mac's addresses and token, and says when it was quit in Windows.
// setup: zsh "$REPO/Tests/App/hooks/real-package.sh"
// settings: {"hooksManualSetup": true}
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// driver: python3 -I "$REPO/Tests/App/hooks/manual-driver.py"
// mock: MOCK_RUN_FILES=1
// timeout: 90

test('overlay', async () => {
	await native('debugHooks', { action: 'start' });
	let status = await until('the helper waiting for Windows', async () => {
		const now = await native('debugHooks');
		return now.setup === 'waiting' && now;
	}, 20000);
	equal([status.manual, status.quit], [true, false], 'it waits for the helper opened in Windows (manual, quit)');

	await driverSaid('DRIVER connected');
	status = await until('the Windows helper connected', async () => {
		const now = await native('debugHooks');
		return now.setup === 'connected' && now.programs.length > 0 && now;
	});
	equal(status.programs, ['Game.exe'], 'its programs');
	equal(status.outdated, true, 'it says the helper in Windows is from another package');

	await native('debugHooks', { action: 'export' });
	await driverSaid('DRIVER zip checked', 30000);
	expect(true, 'the Windows helper is saved (the driver checked the zip)');

	await driverSaid('DRIVER quit');
	status = await until('the quit in Windows', async () => {
		const now = await native('debugHooks');
		return now.setup === 'waiting' && now.quit && now;
	});
	equal([status.manual, status.quit], [true, true], 'it says the helper was quit in Windows');
	await native('debugHooks', { action: 'stop' });
});
