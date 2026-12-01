const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const elements = [];
const events = {};
const calls = [];
const messages = [];
function element(tag) {
    const node = {
        tag, style: {}, append() {}, setAttribute() {}, addEventListener() {},
        attachShadow() { return element("shadow"); }, remove() {}, contains() { return false; },
        setCustomValidity(message) { this.error = message; }, reportValidity() {}
    };
    elements.push(node);
    return node;
}
const window = { addEventListener(name, fn) { events[name] = fn; } };
const document = { addEventListener() {}, createElement: element, documentElement: element("html") };
const location = { href: "https://example.org/", assign(url) { calls.push(url); }, reload() { calls.push("reload"); } };
vm.runInNewContext(fs.readFileSync(require.resolve("../Extension/edges.js"), "utf8"), {
    browser: { runtime: { sendMessage: async message => { messages.push(message); return { canTransfer: true, tabId: 73 }; } } }, window, document, location, URL,
    history: { back() { calls.push("back"); }, forward() { calls.push("forward"); } }
});
(async () => {
    events.pointermove({ isTrusted: true, clientX: 40, clientY: 1 });
    await new Promise(resolve => setImmediate(resolve));
    for (const title of ["Back", "Forward", "Reload"]) {
        elements.find(node => node.title === title).onclick({ isTrusted: true });
    }
    elements.find(node => node.title === "Close current tab").onclick({ isTrusted: true });
    assert.equal(messages.at(-1).action, "close");
    assert.equal(messages.at(-1).id, 73);
    const input = elements.find(node => node.tag === "input");
    const form = elements.find(node => node.tag === "form");
    function enter(value) {
        input.value = value;
        input.oninput();
        form.onsubmit({ isTrusted: true, preventDefault() {} });
    }
    assert.equal(input.value, location.href);
    enter("example.com:8080/read");
    enter("javascript:alert(1)");
    assert.ok(input.error);
    assert.deepEqual(calls, ["back", "forward", "reload", "https://example.com:8080/read"]);
    console.log("PASS top-edge controls with simulated page events");
})().catch(error => { console.error(error); process.exitCode = 1; });
