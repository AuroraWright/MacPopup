// The hooks package's helper checked before it's started, with fake-hooks.swift as the helper and
// helper-check-driver.py changing it: missing, Try Again starts it once it's back; replaced by an unsigned copy, it's
// refused (its signature is checked again once the file changes, not taken from the last check).
// setup: zsh "$REPO/Tests/App/hooks/make-package.sh" && mv "$RUN/Hooks/macpopup-hooks" "$RUN/held-helper"
// env: MACPOPUP_HOOKS_DIRECTORY=$RUN
// driver: python3 -I "$REPO/Tests/App/hooks/helper-check-driver.py"
// mock: MOCK_RUN_FILES=1
// timeout: 60

test('overlay', async () => {
	let status = await native('debugHooks', { action: 'start' });
	equal([status.running, status.problem], [false, 'The hooks package is missing the helper.'], 'no helper: it says so');

	log('driver: restore');
	await driverSaid('DRIVER restored');
	status = await native('debugHooks', { action: 'restart' });
	equal([status.running, status.problem], [true, null], 'Try Again starts it once it\'s back');
	await until('the helper\'s state', async () => (await native('debugHooks')).setup === 'connected');
	await native('debugHooks', { action: 'stop' });

	log('driver: unsigned');
	await driverSaid('DRIVER unsigned');
	status = await native('debugHooks', { action: 'start' });
	equal([status.running, status.problem], [false, 'The hooks package isn’t signed by MacPopup’s developer.'],
		'an unsigned helper in its place is refused');
});
