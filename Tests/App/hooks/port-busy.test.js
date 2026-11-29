// The real hooks package's helper (built by scripts/build-hooks.sh) in manual setup while port 47110, the one it
// listens on for Windows, is held by port-busy-driver.py: it says so at once, instead of waiting for Windows.
// setup: zsh "$REPO/Tests/App/hooks/real-package.sh"
// settings: {"hooksManualSetup": true}
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// driver: python3 -I "$REPO/Tests/App/hooks/port-busy-driver.py"
// mock: MOCK_RUN_FILES=1
// timeout: 60

test('overlay', async () => {
	await driverSaid('DRIVER holding');
	const started = Date.now();
	await native('debugHooks', { action: 'start' });
	const status = await until('the setup failed', async () => {
		const now = await native('debugHooks');
		return (now.setup === 'failed' || now.setup === 'waiting') && now;
	}, 20000);
	equal(status.setup, 'failed', 'the setup fails');
	expect(status.message?.startsWith('Couldn’t listen on port 47110 for Windows'), `with why: ${status.message}`);
	expect(Date.now() - started < 10000, 'within 10 s');
	await native('debugHooks', { action: 'stop' });
});
