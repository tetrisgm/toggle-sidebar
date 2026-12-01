const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
function event() {
    const handlers = new Set();
    return {
        addListener: cb => handlers.add(cb), removeListener: cb => handlers.delete(cb),
        fire: (...args) => handlers.forEach(cb => cb(...args))
    };
}
const onConnect = event(), onDisconnect = event(), onCreated = event(), onUpdated = event();
const received = [];
vm.runInNewContext(fs.readFileSync(require.resolve("../Extension/tab-events.js"), "utf8"), {
    browser: { runtime: { onConnect }, tabs: { onCreated, onUpdated } }
});
onConnect.fire({ name: "minimal-tab-list", sender: { frameId: 0, tab: { windowId: 5 } },
    onDisconnect, postMessage: value => received.push(value) });
onCreated.fire({ windowId: 6 });
onUpdated.fire(4, { status: "complete" }, { windowId: 5 });
assert.equal(received.length, 1);
onCreated.fire({ windowId: 5 });
onUpdated.fire(4, { title: "Updated" }, { windowId: 5 });
assert.equal(received.length, 3);
onDisconnect.fire();
onCreated.fire({ windowId: 5 });
assert.equal(received.length, 3);
console.log("PASS open-rail event filtering and disconnect");
