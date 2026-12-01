const assert = require("node:assert/strict");
const vm = require("node:vm");
const fs = require("node:fs");
let receive;
const removed = [];
const opened = [];
const browser = {
    runtime: { onMessage: { addListener(fn) { receive = fn; } } },
    storage: { session: { get: async key => ({ [key]: key === "source-4" ? 8 : undefined }) } },
    windows: { create: async options => opened.push({ ...options }) },
    tabs: {
        query: async ({ windowId }) => [{ id: windowId * 10, title: "Example", active: true }],
        remove: async id => removed.push(id)
    }
};
vm.runInNewContext(fs.readFileSync(require.resolve("../Extension/edge-background.js"), "utf8"), { browser, URL });
async function request(windowId, action, id, frameId = 0) {
    return receive({ channel: "minimal-edges", action, id }, { frameId, url: "https://example.org/page", tab: { windowId, incognito: true } });
}
(async () => {
    assert.equal((await request(4, "top")).canTransfer, false);
    await request(5, "open-copy");
    await request(4, "open-copy");
    assert.deepEqual(opened, [{ type: "normal", url: "https://example.org/page", incognito: true }]);
    assert.deepEqual(removed, []);
    assert.equal((await request(4, "list"))[0].id, 40);
    assert.equal(await request(5, "list"), undefined);
    await request(4, "close", 50);
    await request(5, "close", 50);
    await request(4, "close", 40, 1);
    assert.deepEqual(removed, []);
    await request(4, "close", 40);
    assert.deepEqual(removed, [40]);
    console.log("PASS compact-window membership and frame isolation");
})().catch(error => { console.error(error); process.exitCode = 1; });
