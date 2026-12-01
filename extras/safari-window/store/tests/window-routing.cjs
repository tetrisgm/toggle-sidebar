const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

async function check(existingSource, honorsTabId, remainingTabs) {
    const tab = { id: 12, windowId: 3, index: 2 };
    const bounds = honorsTabId
        ? { left: -950, top: 40, width: 950, height: 860 }
        : { left: 960, top: 40, width: 950, height: 860 };
    const windows = new Map([[3, { id: 3, type: "normal", incognito: false, ...bounds }]]);
    const storage = {};
    let clicked;
    let nextId = 4;
    const browser = {
        runtime: { getURL: name => require.resolve("../Extension/" + name) },
        windows: {
            get: async id => { if (!windows.has(id)) throw Error("closed"); return windows.get(id); },
            create: async options => {
                for (const [key, value] of Object.entries(bounds)) assert.equal(options[key], value);
                const id = nextId++;
                const window = { ...options, id };
                windows.set(id, window);
                if (honorsTabId) tab.windowId = id;
                return window;
            },
            update: async id => assert.equal(id, tab.windowId),
            onRemoved: { addListener() {} }
        },
        tabs: {
            get: async id => { assert.equal(id, tab.id); return tab; },
            query: async ({ windowId }) => {
                assert.equal(windowId, 3);
                return Array.from({ length: remainingTabs }, () => ({}));
            },
            move: async (id, options) => {
                assert.equal(id, tab.id);
                if (options.windowId === 3) assert.equal(options.index, Math.min(2, remainingTabs));
                tab.windowId = options.windowId;
            },
            update: async id => assert.equal(id, tab.id)
        },
        storage: { session: {
            set: async values => Object.assign(storage, values),
            get: async key => ({ [key]: storage[key] }),
            remove: async key => delete storage[key]
        } },
        action: {
            onClicked: { addListener(fn) { clicked = fn; } },
            setBadgeText: async ({ text }) => assert.equal(text, "")
        }
    };
    vm.runInNewContext(fs.readFileSync(require.resolve("../Extension/background.js"), "utf8"), {
        browser, console, WebAssembly, fetch: async path => ({ arrayBuffer: () => fs.readFileSync(path) })
    });
    await clicked({ ...tab });
    assert.equal(windows.get(tab.windowId).type, "popup");
    if (!existingSource) windows.delete(3);
    await clicked({ ...tab });
    assert.equal(tab.windowId, existingSource ? 3 : 5);
    assert.equal(windows.get(tab.windowId).type, "normal");
}
(async () => {
    for (const source of [true, false]) for (const supports of [true, false]) {
        for (const remaining of [1, 4]) await check(source, supports, remaining);
    }
    console.log("PASS eight live-tab routing scenarios with simulated Safari APIs");
})().catch(error => { console.error(error); process.exitCode = 1; });
