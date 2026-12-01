// Store only the originating Safari window and tab position. URLs, titles and page contents stay in Safari.
const pending = new Set();
const restoredWindows = new Set();
let creatingRegular = 0;
const originKey = id => "source-" + id;

let modulePromise;
function routingModule() {
    if (!modulePromise) {
        modulePromise = fetch(browser.runtime.getURL("routing.wasm"))
            .then(response => response.arrayBuffer())
            .then(bytes => WebAssembly.instantiate(bytes))
            .then(result => result.instance.exports)
            .catch(error => { modulePromise = undefined; throw error; });
    }
    return modulePromise;
}

async function toggleWindow(tab) {
    const routing = await routingModule();
    let source, saved, originalId, created, count;
    let enteringCompact = false;
    function create(type) {
        const options = { type, tabId: tab.id, incognito: source.incognito };
        const { left, top, width, height } = source;
        if ([left, top, width, height].every(Number.isInteger) && width > 0 && height > 0) {
            Object.assign(options, { left, top, width, height });
        }
        return browser.windows.create(options);
    }
    // The order matches Step in rust/routing.rs. Each operation returns its observation to Rust.
    const operations = [
        async function inspect() {
            source = await browser.windows.get(tab.windowId);
            enteringCompact = source.type !== "popup";
            return !enteringCompact;
        },
        async function readOrigin() {
            const key = originKey(source.id);
            saved = (await browser.storage.session.get(key))[key];
            originalId = Number.isInteger(saved) ? saved : saved?.windowId;
            return Number.isInteger(originalId);
        },
        async function inspectOrigin() {
            const original = await browser.windows.get(originalId).catch(() => null);
            return original?.type === "normal" && original.incognito === source.incognito;
        },
        async function countTabs() { count = (await browser.tabs.query({ windowId: originalId })).length; },
        () => browser.tabs.move(tab.id, { windowId: originalId, index: routing.restore_index(saved?.index ?? -1, count) }),
        () => browser.tabs.update(tab.id, { active: true }),
        () => browser.windows.update(originalId, { focused: true }),
        async function createCompact() { created = await create("popup"); },
        async function createRegular() {
            creatingRegular++;
            try {
                created = await create("normal");
                restoredWindows.add(created.id);
            } finally {
                creatingRegular--;
            }
        },
        async function checkMove() { return (await browser.tabs.get(tab.id)).windowId === created.id; },
        () => browser.tabs.move(tab.id, { windowId: created.id, index: 0 }),
        () => browser.storage.session.set({ [originKey(created.id)]: { windowId: source.id, index: tab.index } }),
        () => browser.tabs.update(tab.id, { active: true })
    ];
    let step = routing.next(-1, false, false);
    while (step !== operations.length) {
        const observation = await operations[step]();
        step = routing.next(step, Boolean(observation), enteringCompact);
    }
}

browser.windows.onRemoved.addListener(id => {
    restoredWindows.delete(id);
    return browser.storage.session.remove(originKey(id));
});
async function toggleTab(tab) {
    if (!Number.isInteger(tab.id) || pending.has(tab.id)) return;
    if (typeof browser.tabs.move !== "function") {
        await browser.runtime.openOptionsPage();
        return;
    }
    pending.add(tab.id);
    try {
        await toggleWindow(tab);
        await browser.action.setBadgeText({ text: "" });
    } catch (error) {
        await browser.action.setBadgeText({ text: "!" });
        console.error("Safari could not move this tab into the requested window.", error);
    } finally {
        pending.delete(tab.id);
    }
}

browser.action.onClicked.addListener(toggleTab);
