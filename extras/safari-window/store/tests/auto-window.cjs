const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

async function check({ automatic, type = "normal", count = 1, restored = false, focused = true, canMove = true }) {
    let created, scheduled;
    const toggled = [];
    vm.runInNewContext(fs.readFileSync(require.resolve("../Extension/auto-window.js"), "utf8"), {
        browser: {
            windows: { onCreated: { addListener(f) { created = f; } }, get: async () => ({ type, focused }) },
            tabs: { move: canMove ? () => {} : undefined, query: async () => Array.from({ length: count }, () => ({ id: 5, active: true })) },
            storage: { local: { get: async () => ({ automatic }) } }
        },
        creatingRegular: 0, restoredWindows: new Set(restored ? [12] : []),
        setTimeout(f) { scheduled = f; }, toggleTab(tab) { toggled.push(tab.id); }
    });
    created({ id: 12, type });
    if (scheduled) await scheduled();
    return toggled;
}
(async () => {
    assert.deepEqual(await check({}), [5]);
    for (const config of [{ automatic: false }, { canMove: false }, { type: "popup" }, { count: 2 }, { restored: true }, { focused: false }]) {
        assert.deepEqual(await check(config), []);
    }
    console.log("PASS automatic adoption and exclusions with simulated window events");
})().catch(error => { console.error(error); process.exitCode = 1; });
