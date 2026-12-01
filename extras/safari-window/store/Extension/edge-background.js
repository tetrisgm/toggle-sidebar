// Trust Safari's sender identity and check window membership again before each mutation.
browser.runtime.onMessage.addListener(async (message, sender) => {
    if (message?.channel === "minimal-toolbar") {
        if (sender.url !== browser.runtime.getURL("options.html")) return false;
        const tab = await browser.tabs.get(message.tabId);
        if (message.action === "toggle") return toggleTab(tab);
        if (message.action !== "fresh") return false;
        const url = new URL(message.url);
        if (!["https:", "http:"].includes(url.protocol)) return false;
        const win = await browser.windows.create({ type: "popup", url: url.href, incognito: tab.incognito });
        await browser.storage.session.set({ [originKey(win.id)]: { fresh: true } });
        return true;
    }
    if (message?.channel !== "minimal-edges" || sender.frameId !== 0 || !sender.tab) return;
    const windowId = sender.tab.windowId;
    const key = "source-" + windowId;
    if ((await browser.storage.session.get(key))[key] == null) return;
    const canTransfer = typeof browser.tabs.move === "function";
    if (message.action === "top") return { canTransfer, tabId: sender.tab.id };
    if (message.action === "open-copy" && !canTransfer) {
        const url = new URL(sender.url);
        if (url.protocol === "https:" || url.protocol === "http:") {
            await browser.windows.create({ type: "normal", url: url.href, incognito: sender.tab.incognito });
        }
        return;
    }
    const tabs = await browser.tabs.query({ windowId });
    const target = tabs.find(tab => tab.id === message.id);
    switch (message.action) {
        case "list":
            return tabs.map((tab, index) => ({
                id: tab.id, title: tab.title || "Tab " + (index + 1), active: tab.active
            }));
        case "select":
            if (target) await browser.tabs.update(target.id, { active: true });
            break;
        case "close":
            if (target) await browser.tabs.remove(target.id);
            break;
        case "new":
            await browser.tabs.create({ windowId, active: true });
            break;
        case "restore":
            await toggleTab(sender.tab);
            break;
    }
});
